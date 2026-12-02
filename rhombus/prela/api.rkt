#lang racket/base
;; The backend as the Rhombus front end calls it: Rhombus-friendly names,
;; operators as strings, and Rhombus lists (treelists) accepted wherever a
;; list of expressions is.

(require racket/pretty racket/list
         (prefix-in ir: "ir.rkt") "stage.rkt")
(provide make_table rows column compose prod restrict minus group_by flat collect
         filter_rel map_rel reduce
         rel_compare rel_arith rel_contains
         const expr_arith expr_compare expr_and expr_or expr_not expr_cond expr_contains expr_agg
         inputs result key_size val_size explain_string timings is_rel is_expr)

(define (->list s) (if (list? s) s (for/list ([x s]) x)))
(define (op s) (string->symbol s))

(define (make_table name file size-col holes) (ir:make-table name file size-col holes))
(define rows ir:rows)
;; ty: "int", "float", "str", or a table (a foreign key).
(define (column t name ty) (ir:column t name (if (string? ty) (string->symbol ty) ty)))
(define compose ir:compose)
(define prod ir:prod)
(define restrict ir:restrict)
(define minus ir:minus)
(define group_by ir:group-by)
(define flat ir:flat)
(define collect ir:collect)
(define filter_rel ir:filter-rel)
(define (map_rel r es) (ir:map-rel r (->list es)))
(define (reduce r es) (ir:reduce r (->list es)))
(define (rel_compare o a b) (ir:rel-compare (op o) a b))
(define (rel_arith o a b) (ir:rel-arith (op o) a b))
(define rel_contains ir:rel-contains)

(define const ir:const)
(define (expr_arith o a b) (ir:expr-arith (op o) a b))
(define (expr_compare o a b) (ir:expr-compare (op o) a b))
(define expr_and ir:expr-and)
(define expr_or ir:expr-or)
(define expr_not ir:expr-not)
(define expr_cond ir:expr-cond)
(define expr_contains ir:expr-contains)
(define (expr_agg o a) (ir:expr-agg (op o) a))

;; One input expression per value component of r: a closure's arguments.
(define (inputs r)
  (for/list ([ty (ir:rel-val r)] [i (in-naturals)]) (ir:input i ty)))

(define result query-rows)
(define (key_size r) (length (ir:rel-dom r)))
(define (val_size r) (length (ir:rel-val r)))
(define (explain_string r) (string->immutable-string (pretty-format (explain r) 100 #:mode 'write)))
(define (timings) (last-timings))
(define is_rel ir:rel?)
(define is_expr ir:expr?)
