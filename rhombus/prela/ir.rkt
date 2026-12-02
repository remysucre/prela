#lang racket/base
;; The typed IR: relations and scalar expressions, checked as they are built
;; (as rust/dyn/src/rel.rs and expr.rs do).
;;
;; A type is a list of component types, so tuples flatten under `&` by
;; `append` and the unit type is '(). Component types are 'int, 'float,
;; 'str, 'bool, or a table (a row id of that table).
;;
;; A relation maps domain elements to values. Which evaluation modes a node
;; supports is fixed here: `drive?` (enumerate its pairs) and `probe?` (find
;; the values at a given domain element), as in the static engine.

(require racket/match racket/list racket/string)
(provide (struct-out table) (struct-out rel) (struct-out expr)
         type->string
         make-table rows column compose prod restrict minus filter-rel map-rel
         group-by flat reduce collect
         rel-compare rel-arith rel-contains
         input const expr-arith expr-compare expr-and expr-or expr-not expr-cond
         expr-contains expr-agg expr-type agg-op?)

;; A table: its name, cache file prefix, one column to read its size from,
;; and the column whose -1 entries mark dead rows (or #f).
(struct table (name file size-col holes) #:transparent)
(define (make-table name file size-col holes) (table name file size-col holes))

(struct rel (node args dom val drive? probe?))
(struct expr (node args type) #:transparent)

(define (component->string t)
  (if (table? t) (table-name t) (symbol->string t)))
(define (type->string ty)
  (match ty
    ['() "unit"]
    [(list t) (component->string t)]
    [_ (string-append "(" (string-join (map component->string ty) ", ") ")")]))

(define (check ok? fmt . args)
  (unless ok? (raise-user-error (apply format fmt args))))

(define (must-probe who r)
  (check (rel-probe? r)
         "~a: this relation can only be enumerated (build an index of it with .collect())" who))
(define (must-drive who r)
  (check (rel-drive? r) "~a: this relation can only be looked up" who))

;; --- Relations -------------------------------------------------------------

(define (rows t) (rel 'rows (list t) (list t) (list t) #t #t))

;; `ty` is a component type: 'int, 'float, 'str, or a table for a foreign key.
(define (column t name ty) (rel 'column (list t name) (list t) (list ty) #t #t))

;; a.select(b): b's values at a's values.
(define (compose a b)
  (check (equal? (rel-val a) (rel-dom b))
         "select: ~a-valued relation composed with a ~a-keyed one"
         (type->string (rel-val a)) (type->string (rel-dom b)))
  (must-probe "select" b)
  (rel 'compose (list a b) (rel-dom a) (rel-val b) (rel-drive? a) (rel-probe? a)))

;; a & b: both values, at the domain elements they share.
(define (prod a b)
  (check (equal? (rel-dom a) (rel-dom b))
         "&: relations keyed by ~a and ~a" (type->string (rel-dom a)) (type->string (rel-dom b)))
  (must-probe "&" b)
  (rel 'prod (list a b) (rel-dom a) (append (rel-val a) (rel-val b)) (rel-drive? a) (rel-probe? a)))

;; a.with(b): a's pairs whose value is a key of b.
(define (restrict a b)
  (check (equal? (rel-val a) (rel-dom b))
         "with: ~a-valued relation restricted by a ~a-keyed one"
         (type->string (rel-val a)) (type->string (rel-dom b)))
  (must-probe "with" b)
  (rel 'restrict (list a b) (rel-dom a) (rel-val a) (rel-drive? a) (rel-probe? a)))

;; a.minus(b): a's pairs whose key is not a key of b.
(define (minus a b)
  (check (equal? (rel-dom a) (rel-dom b))
         "minus: relations keyed by ~a and ~a" (type->string (rel-dom a)) (type->string (rel-dom b)))
  (must-probe "minus" b)
  (rel 'minus (list a b) (rel-dom a) (rel-val a) (rel-drive? a) (rel-probe? a)))

;; `p` is a boolean expression over a's value components.
(define (filter-rel a p)
  (check (equal? (expr-type p) '(bool)) "filter: predicate is ~a, not bool" (type->string (expr-type p)))
  (check-row-level "filter" p)
  (rel 'filter (list a p) (rel-dom a) (rel-val a) (rel-drive? a) (rel-probe? a)))

;; `es` are expressions over a's value components; the new value is their tuple.
(define (map-rel a es)
  (for-each (lambda (e) (check-row-level "map" e)) es)
  (rel 'map (list a es) (rel-dom a) (append-map expr-type es) (rel-drive? a) (rel-probe? a)))

;; set.group_by(key): set's values, keyed by key's value at each of them.
(define (group-by set key)
  (check (equal? (rel-val set) (rel-dom key))
         "group_by: ~a-valued relation grouped by a ~a-keyed key"
         (type->string (rel-val set)) (type->string (rel-dom key)))
  (must-drive "group_by" set)
  (must-probe "group_by" key)
  (rel 'group-by (list set key) (rel-val key) (rel-val set) #t #f))

;; Every value of a, under the one unit key.
(define (flat a)
  (must-drive "flat" a)
  (rel 'flat (list a) '() (rel-val a) #t #f))

;; a.reduce(f): `outs` are expressions over a's value components in which
;; aggregate calls appear; each key's value is their tuple over its values.
(define (reduce a outs)
  (must-drive "reduce" a)
  (for ([e outs])
    (check (memq (expr-level e) '(const agg))
           "reduce: result ~a uses a value outside an aggregate" (expr-node e)))
  (rel 'reduce (list a outs) (rel-dom a) (append-map expr-type outs) #t #f))

;; a.collect(): an index of a, built when the query runs.
(define (collect a)
  (must-drive "collect" a)
  (rel 'collect (list a) (rel-dom a) (rel-val a) #t #t))

;; a <op> b, where b is a relation or a constant: a's pairs where it holds.
(define (rel-compare op a b)
  (define p
    (if (rel? b)
        (expr-compare op (input 0 (car (rel-val a))) (input 1 (car (rel-val b))))
        (expr-compare op (input 0 (car (rel-val a))) (const b))))
  (check-single op a)
  (if (rel? b)
      (begin (check-single op b)
             (map-rel (filter-rel (prod a b) p) (list (input 0 (car (rel-val a))))))
      (filter-rel a p)))

;; a <op> b, pointwise; either side may be a constant.
(define (rel-arith op a b)
  (cond
    [(and (rel? a) (rel? b))
     (check-single op a) (check-single op b)
     (map-rel (prod a b) (list (expr-arith op (input 0 (car (rel-val a))) (input 1 (car (rel-val b))))))]
    [(rel? a)
     (check-single op a)
     (map-rel a (list (expr-arith op (input 0 (car (rel-val a))) (const b))))]
    [else
     (check-single op b)
     (map-rel b (list (expr-arith op (const a) (input 0 (car (rel-val b))))))]))

(define (rel-contains a s)
  (check-single "contains" a)
  (filter-rel a (expr-contains (input 0 (car (rel-val a))) s)))

(define (check-single who r)
  (check (= 1 (length (rel-val r))) "~a: needs a single-valued relation, not ~a"
         who (type->string (rel-val r))))

;; --- Scalar expressions ----------------------------------------------------
;; Their type is a one-element list, like a relation's value type.

(define (input i ty) (expr 'input (list i) (list ty)))

(define (const v)
  (expr 'const (list v)
        (list (cond [(fixnum? v) 'int] [(flonum? v) 'float] [(string? v) 'str] [(boolean? v) 'bool]
                    [else (raise-user-error (format "unsupported constant ~e" v))]))))

(define (numeric? ty) (memq (car ty) '(int float)))

(define (expr-arith op a b)
  (check (and (numeric? (expr-type a)) (numeric? (expr-type b)))
         "~a: arithmetic on ~a and ~a" op (type->string (expr-type a)) (type->string (expr-type b)))
  (define int? (and (eq? (car (expr-type a)) 'int) (eq? (car (expr-type b)) 'int)))
  (case op
    [(div mod) (check int? "~a: needs ints, not ~a and ~a" op
                      (type->string (expr-type a)) (type->string (expr-type b)))])
  (expr 'arith (list op a b)
        (list (if (and int? (not (eq? op '/))) 'int 'float))))

(define (expr-compare op a b)
  (define ta (car (expr-type a)))
  (define tb (car (expr-type b)))
  (check (or (and (numeric? (expr-type a)) (numeric? (expr-type b)))
             (and (equal? ta tb) (memq op '(== !=))))
         "~a: comparing ~a and ~a" op (component->string ta) (component->string tb))
  (expr 'compare (list op a b) '(bool)))

(define (check-bool who e)
  (check (equal? (expr-type e) '(bool)) "~a: ~a is not a bool" who (type->string (expr-type e))))
(define (expr-and a b) (check-bool "&&" a) (check-bool "&&" b) (expr 'and (list a b) '(bool)))
(define (expr-or a b) (check-bool "||" a) (check-bool "||" b) (expr 'or (list a b) '(bool)))
(define (expr-not a) (check-bool "!" a) (expr 'not (list a) '(bool)))

(define (expr-cond c a b)
  (check-bool "cond" c)
  (define ta (expr-type a))
  (define tb (expr-type b))
  (check (or (equal? ta tb) (and (numeric? ta) (numeric? tb)))
         "cond: branches are ~a and ~a" (type->string ta) (type->string tb))
  (expr 'cond (list c a b) (if (equal? ta tb) ta '(float))))

(define (expr-contains a s)
  (check (equal? (expr-type a) '(str)) "contains: ~a is not a str" (type->string (expr-type a)))
  (expr 'contains (list a s) '(bool)))

(define (agg-op? op) (memq op '(sum avg min max count)))

(define (expr-agg op a)
  (check (eq? (expr-level a) 'row) "~a: argument must be a per-value expression" op)
  (case op
    [(sum avg min max)
     (check (numeric? (expr-type a)) "~a of ~a" op (type->string (expr-type a)))])
  (expr 'agg (list op a)
        (case op
          [(count) '(int)]
          [(avg) '(float)]
          [else (expr-type a)])))

;; 'const (no inputs), 'row (inputs outside aggregates) or 'agg.
(define (expr-level e)
  (match (expr-node e)
    ['input 'row]
    ['const 'const]
    ['agg 'agg]
    [_ (let ([levels (map expr-level (filter expr? (expr-args e)))])
         (cond [(and (memq 'row levels) (memq 'agg levels))
                (raise-user-error "mixing per-value and aggregate expressions")]
               [(memq 'row levels) 'row]
               [(memq 'agg levels) 'agg]
               [else 'const]))]))

(define (check-row-level who e)
  (check (not (eq? (expr-level e) 'agg)) "~a: aggregates are only allowed in reduce" who))
