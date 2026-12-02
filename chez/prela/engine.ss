;;; The Prela combinators, ported from rust/src/engine.rs in its CPS style.
;;;
;;; A relation is a record of three procedures, the Rust traits' methods:
;;;
;;;   drive  (k)     calls (k x v) for every pair (x, v)          — Drive
;;;   probe  (x k)   calls (k v) for every value at x            — Probe
;;;   any    (x p)   whether some value v at x has (p v)         — probe_any
;;;
;;; `member?` is `any` with a constant-true predicate. A relation that
;;; cannot be probed without an index (group-by, inv) has #f for probe/any.
;;;
;;; Tuples are pairs, nested left as Rust's `.and` nests them:
;;; (& (& q e) d) has values ((q . e) . d).
;;;
;;; This file is not a library: the harness splices these definitions and
;;; a query into one expression and `compile`s it, so that Chez's cp0 can
;;; inline the combinators into the query (Chez only inlines across
;;; library boundaries for very small procedures).

(define-record-type rel (fields drive probe any))

(define (drive r k) ((rel-drive r) k))
(define (probe r x k) ((rel-probe r) x k))
(define (any? r x p) ((rel-any r) x p))
(define (member? r x) ((rel-any r) x (lambda (v) #t)))

;; ===== base relations ====================================================

;; The live rows of a table: row → row.
(define (rows db t)
  (let ([n (db-table-size db t)] [live (db-table-live db t)])
    (make-rel
      (lambda (k)
        (do ([i 0 (fx+ i 1)]) ((fx= i n))
          (when (or (not live) (fx>= (fxvector-ref live i) 0)) (k i i))))
      (lambda (x k) (k x))
      (lambda (x p) (p x)))))

;; A column: row → value, read with `ref`. Driving skips the table's dead
;; rows; probes come through foreign keys, which only name live rows.
(define (column db t ref)
  (let ([n (db-table-size db t)] [live (db-table-live db t)])
    (make-rel
      (lambda (k)
        (do ([i 0 (fx+ i 1)]) ((fx= i n))
          (when (or (not live) (fx>= (fxvector-ref live i) 0)) (k i (ref i)))))
      (lambda (x k) (k (ref x)))
      (lambda (x p) (p (ref x))))))

;; Int and foreign-key columns, float columns, string columns.
(define (fx-col db t name)
  (let ([v (db-column db t name)]) (column db t (lambda (i) (fxvector-ref v i)))))
(define (fl-col db t name)
  (let ([v (db-column db t name)]) (column db t (lambda (i) (flvector-ref v i)))))
(define (str-col db t name)
  (let ([v (db-column db t name)]) (column db t (lambda (i) (vector-ref v i)))))

;; ===== combinators =======================================================

;; a.select(b): (x, z) for (x, y) in a and (y, z) in b.
(define (select a b)
  (make-rel
    (lambda (k) (drive a (lambda (x m) (probe b m (lambda (r) (k x r))))))
    (lambda (x k) (probe a x (lambda (m) (probe b m k))))
    (lambda (x p) (any? a x (lambda (m) (any? b m p))))))

;; a.and(b): (x, (y . z)) for (x, y) in a and (x, z) in b.
(define (& a b)
  (make-rel
    (lambda (k) (drive a (lambda (x u) (probe b x (lambda (w) (k x (cons u w)))))))
    (lambda (x k) (probe a x (lambda (u) (probe b x (lambda (w) (k (cons u w)))))))
    (lambda (x p) (any? a x (lambda (u) (any? b x (lambda (w) (p (cons u w)))))))))

;; a.with(b): the pairs of a whose value is a member of b.
(define (with a b)
  (make-rel
    (lambda (k) (drive a (lambda (x v) (when (member? b v) (k x v)))))
    (lambda (x k) (probe a x (lambda (v) (when (member? b v) (k v)))))
    (lambda (x p) (any? a x (lambda (v) (and (member? b v) (p v)))))))

;; a.minus(b): the pairs of a whose domain element is not a member of b.
(define (minus a b)
  (make-rel
    (lambda (k) (drive a (lambda (x v) (unless (member? b x) (k x v)))))
    (lambda (x k) (unless (member? b x) (probe a x k)))
    (lambda (x p) (and (not (member? b x)) (any? a x p)))))

;; a.filt(f): the pairs whose value satisfies f.
(define (filt a f)
  (make-rel
    (lambda (k) (drive a (lambda (x v) (when (f v) (k x v)))))
    (lambda (x k) (probe a x (lambda (v) (when (f v) (k v)))))
    (lambda (x p) (any? a x (lambda (v) (and (f v) (p v)))))))

;; a.map(f): f applied to every value.
(define (rmap a f)
  (make-rel
    (lambda (k) (drive a (lambda (x v) (k x (f v)))))
    (lambda (x k) (probe a x (lambda (v) (k (f v)))))
    (lambda (x p) (any? a x (lambda (v) (p (f v)))))))

;; set.group_by(key): (k, y) for (_, y) in set and (y, k) in key.
(define (group-by set key)
  (make-rel
    (lambda (k) (drive set (lambda (_ y) (probe key y (lambda (g) (k g y))))))
    #f #f))

;; a.inv(): (y, x) for (x, y) in a.
(define (inv a)
  (make-rel (lambda (k) (drive a (lambda (x y) (k y x)))) #f #f))

;; Comparisons against a constant, as filters.
(define (eq a c) (filt a (lambda (v) (equal? v c))))
(define (lt a c) (filt a (lambda (v) (< v c))))
(define (le a c) (filt a (lambda (v) (<= v c))))
(define (gt a c) (filt a (lambda (v) (> v c))))
(define (during a lo hi) (filt a (lambda (v) (and (>= v lo) (< v hi)))))
(define (between a lo hi) (filt a (lambda (v) (and (>= v lo) (<= v hi)))))

;; ===== builds: the only hash tables =====================================

;; A relation backed by a hash table from domain element to one value.
(define (table-rel h)
  (make-rel
    (lambda (k) (let-values ([(xs vs) (hashtable-entries h)]) (vector-for-each k xs vs)))
    (lambda (x k) (let ([v (hashtable-ref h x h)]) (unless (eq? v h) (k v))))
    (lambda (x p) (let ([v (hashtable-ref h x h)]) (and (not (eq? v h)) (p v))))))

;; A hash table for keys like `x`. Rust picks a hash function per key type
;; at compile time; here the first key decides: fixnums (row ids, ints) get
;; an eqv table, anything else (strings, tuples) an equal-hash one, which
;; is ~5x slower on fixnums.
(define (table-for x)
  (if (fixnum? x) (make-eqv-hashtable) (make-hashtable equal-hash equal?)))

;; q.fold(init, op): per domain element, op folded over its values.
(define (fold q init op)
  (let ([h #f])
    (drive q (lambda (x v)
               (unless h (set! h (table-for x)))
               (hashtable-update! h x (lambda (s) (op s v)) init)))
    (table-rel (or h (make-eqv-hashtable)))))

;; fold with a mutable state per domain element: (init) makes a fresh one,
;; (update! s v) folds v into it in place. With an flvector state the
;; float sums are stored unboxed, where `fold` returns a new state per row.
(define (fold! q init update!)
  (let ([h #f])
    (drive q (lambda (x v)
               (unless h (set! h (table-for x)))
               (let ([s (hashtable-ref h x #f)])
                 (if s
                     (update! s v)
                     (let ([s (init)]) (hashtable-set! h x s) (update! s v))))))
    (table-rel (or h (make-eqv-hashtable)))))

;; q.fold_flat(init, op): op folded over all values.
(define (fold-flat q init op)
  (let ([s init])
    (drive q (lambda (x v) (set! s (op s v))))
    s))

;; q.collect(): an index from domain element to its values.
(define (collect q)
  (let ([h #f])
    (drive q (lambda (x v)
               (unless h (set! h (table-for x)))
               (hashtable-update! h x (lambda (vs) (cons v vs)) '())))
    (let ([h (or h (make-eqv-hashtable))])
      (make-rel
        (lambda (k) (let-values ([(xs vss) (hashtable-entries h)])
                      (vector-for-each (lambda (x vs) (for-each (lambda (v) (k x v)) (reverse vs))) xs vss)))
        (lambda (x k) (for-each k (reverse (hashtable-ref h x '()))))
        (lambda (x p) (exists p (hashtable-ref h x '())))))))

;; The pairs of a relation, as a list of (x . v).
(define (pairs q)
  (let ([out '()])
    (drive q (lambda (x v) (set! out (cons (cons x v) out))))
    (reverse out)))
