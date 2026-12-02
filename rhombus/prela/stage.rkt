#lang racket/base
;; The staged backend: the static engine's drive/probe evaluation, run at
;; code-generation time. `drive` and `probe` take continuations, as in
;; rust/dyn/src/interp.rs, but where the interpreter passes values, they
;; pass *code* for values, and return the code of the loop they would run.
;; Fusion is therefore guaranteed by construction: a query becomes one Chez
;; lambda of nested loops, compiled with `vm-eval` at optimize-level 3.
;;
;; Representation in generated code:
;;   - a value is a list of components (tuples flatten), each an `sv`: its
;;     component type, the code computing it, and what is known statically —
;;     an int's range, a string's dictionary;
;;   - ints and row ids are fixnums, floats flonums, strings dictionary
;;     codes (so comparing with a constant is comparing codes);
;;   - a probe's code evaluates to #t to stop early (membership) or #f to
;;     go on, as ControlFlow does in the interpreter;
;;   - group keys are packed into one fixnum from their components' ranges;
;;     small key domains index plain arrays, larger ones a hash table.

(require racket/match racket/string racket/runtime-path
         (only-in racket/list take last index-of append* count)
         (only-in racket/fixnum most-positive-fixnum most-negative-fixnum)
         ffi/unsafe/vm
         "ir.rkt" "store.rkt")
(provide current-store query-rows explain last-timings)

(define-runtime-path runtime-file "runtime.ss")
(define runtime-defs
  (call-with-input-file runtime-file
    (lambda (in) (let loop () (let ([x (read in)]) (if (eof-object? x) '() (cons x (loop))))))))

(define-runtime-path default-cache "../../cache")
(define current-store
  (let ([st #f])
    (case-lambda
      [() (or st (begin (set! st (open-store (or (getenv "PRELA_CACHE") default-cache))) st))]
      [(s) (set! st s)])))

;; (codegen compile run) seconds of the last query.
(define last-timings (make-parameter #f))

;; --- Code generation state -------------------------------------------------

;; consts: values the code refers to (columns, dictionaries), passed in a
;; vector; prelude: (var init) bindings run before the main loop (index
;; builds); indexes: rel → its index layout, so each is built once.
(struct gen ([consts #:mutable] [prelude #:mutable] indexes [counter #:mutable]))

(define (fresh g base)
  (set-gen-counter! g (add1 (gen-counter g)))
  (string->symbol (format "~a_~a" base (gen-counter g))))

;; The variable bound to `v` in the generated code.
(define (lift! g v)
  (cond [(assq v (gen-consts g)) => cdr]
        [else (define x (fresh g 'k))
              (set-gen-consts! g (cons (cons v x) (gen-consts g)))
              x]))

(define (add-prelude! g var init)
  (set-gen-prelude! g (append (gen-prelude g) (list (list var init)))))

;; A value component: type, code, range (ints, row ids; else #f) and
;; dictionary (strings).
(struct sv (type code lo hi dict))

(define (atom? c) (or (symbol? c) (number? c) (boolean? c)))

;; Binds each component's code to a variable unless it is already atomic,
;; then calls (body svs) with the bound components.
(define (let-svs g svs body)
  (define binds '())
  (define bound
    (for/list ([s svs])
      (if (atom? (sv-code s))
          s
          (let ([x (fresh g 'v)])
            (set! binds (cons (list x (sv-code s)) binds))
            (struct-copy sv s [code x])))))
  (if (null? binds) (body bound) `(let* ,(reverse binds) ,(body bound))))

(define (store) (current-store))
(define (table-size t) (store-table-size (store) (table-file t) (table-size-col t)))
(define (row-sv t code) (sv t code 0 (sub1 (table-size t)) #f))

;; Code that runs (body) if row `x` of table t is live, else is #f.
(define (if-live g t x body)
  (if (table-holes t)
      (let ([holes (lift! g (car (store-int-column (store) (table-file t) (table-holes t))))])
        `(if (fx= (fxvector-ref ,holes ,x) -1) #f ,(body)))
      (body)))

;; --- drive and probe ---------------------------------------------------------
;; (drive g r k): k receives key and value components, returns code.
;; (probe g r xs k): xs are the domain element's components; k receives
;; value components. Both return code evaluating to #t to stop, else #f.

(define (drive g r k)
  (match* ((rel-node r) (rel-args r))
    [('rows (list t))
     (define i (fresh g 'i))
     (define x (row-sv t i))
     (loop-code i (table-size t) (if-live g t i (lambda () (k (list x) (list x)))))]
    [('column (list t _))
     (define i (fresh g 'i))
     (define x (row-sv t i))
     (loop-code i (table-size t) (probe g r (list x) (lambda (v) (k (list x) v))))]
    [('compose (list a b)) (drive g a (lambda (x y) (probe g b y (lambda (z) (k x z)))))]
    [('prod (list a b)) (drive g a (lambda (x y) (probe g b x (lambda (z) (k x (append y z))))))]
    [('restrict (list a b)) (drive g a (lambda (x y) `(if ,(member-code g b y) ,(k x y) #f)))]
    [('minus (list a b)) (drive g a (lambda (x y) `(if ,(member-code g b x) #f ,(k x y))))]
    [('filter (list a p)) (drive g a (lambda (x y) `(if ,(sv-code (gen-expr g p y '())) ,(k x y) #f)))]
    [('map (list a es)) (drive g a (lambda (x y) (let-svs g (map (lambda (e) (gen-expr g e y '())) es)
                                                      (lambda (z) (k x z)))))]
    [('group-by (list set key)) (drive g set (lambda (_ y) (probe g key y (lambda (kk) (k kk y)))))]
    [('flat (list a)) (drive g a (lambda (_ y) (k '() y)))]
    [('reduce (list a outs)) (drive-reduce g a outs k)]
    [('collect (list a)) (drive-index g (index-for g r) k)]))

(define (probe g r xs k)
  (match* ((rel-node r) (rel-args r))
    [('rows (list t)) (if-live g t (sv-code (car xs)) (lambda () (k xs)))]
    [('column (list t name)) (probe-column g t name (car (rel-val r)) (sv-code (car xs)) k)]
    [('compose (list a b)) (probe g a xs (lambda (y) (probe g b y k)))]
    [('prod (list a b)) (probe g a xs (lambda (y) (probe g b xs (lambda (z) (k (append y z))))))]
    [('restrict (list a b)) (probe g a xs (lambda (y) `(if ,(member-code g b y) ,(k y) #f)))]
    [('minus (list a b)) `(if ,(member-code g b xs) #f ,(probe g a xs k))]
    [('filter (list a p)) (probe g a xs (lambda (y) `(if ,(sv-code (gen-expr g p y '())) ,(k y) #f)))]
    [('map (list a es)) (probe g a xs (lambda (y) (let-svs g (map (lambda (e) (gen-expr g e y '())) es) k)))]
    [('collect (list a)) (probe-index g (index-for g r) xs k)]))

;; Whether xs is a key of r.
(define (member-code g r xs) (probe g r xs (lambda (_) #t)))

(define (loop-code i n body)
  `(do ([,i 0 (fx+ ,i 1)]) ((fx= ,i ,n) #f) ,body))

(define (probe-column g t name ty x k)
  (define file (table-file t))
  (if-live
   g t x
   (lambda ()
     (define v (fresh g 'c))
     (case ty
       [(int)
        (match-define (list vec lo hi) (store-int-column (store) file name))
        `(let ([,v (fxvector-ref ,(lift! g vec) ,x)]) ,(k (list (sv 'int v lo hi #f))))]
       [(float)
        `(let ([,v (flvector-ref ,(lift! g (store-float-column (store) file name)) ,x)])
           ,(k (list (sv 'float v #f #f #f))))]
       [(str)
        (match-define (list codes strings) (store-str-column (store) file name))
        `(let ([,v (fxvector-ref ,(lift! g codes) ,x)])
           ,(k (list (sv 'str v 0 (sub1 (vector-length strings)) strings))))]
       [else ; a foreign key: -1 is a hole
        (define vec (car (store-int-column (store) file name)))
        `(let ([,v (fxvector-ref ,(lift! g vec) ,x)])
           (if (fx= ,v -1) #f ,(k (list (row-sv ty v)))))]))))

;; --- Scalar expressions ----------------------------------------------------

;; The component computed by `e`, given the value components `ins` and, in
;; reduce, the aggregate results `slots`.
(define (gen-expr g e ins slots)
  (define (sub e) (gen-expr g e ins slots))
  (match* ((expr-node e) (expr-args e))
    [('input (list i)) (list-ref ins i)]
    [('slot (list j)) (list-ref slots j)]
    [('count '()) (last slots)]
    [('const (list v))
     (cond [(fixnum? v) (sv 'int v v v #f)]
           [(flonum? v) (sv 'float v #f #f #f)]
           [(boolean? v) (sv 'bool v #f #f #f)]
           ;; A string constant only appears in a comparison, which looks
           ;; it up in the other side's dictionary.
           [else (sv 'str v #f #f #f)])]
    [('arith (list op a b)) (gen-arith op (sub a) (sub b))]
    [('compare (list op a b)) (gen-compare g op a b (sub a) (sub b))]
    [('and (list a b)) (sv 'bool `(and ,(sv-code (sub a)) ,(sv-code (sub b))) #f #f #f)]
    [('or (list a b)) (sv 'bool `(or ,(sv-code (sub a)) ,(sv-code (sub b))) #f #f #f)]
    [('not (list a)) (sv 'bool `(not ,(sv-code (sub a))) #f #f #f)]
    [('cond (list c a b))
     (define-values (x y) (values (sub a) (sub b)))
     (define ty (car (expr-type e)))
     (sv ty `(if ,(sv-code (sub c)) ,(as-type ty x) ,(as-type ty y))
         (and (sv-lo x) (sv-lo y) (min (sv-lo x) (sv-lo y)))
         (and (sv-hi x) (sv-hi y) (max (sv-hi x) (sv-hi y)))
         (and (eq? (sv-dict x) (sv-dict y)) (sv-dict x)))]
    [('contains (list a s))
     (define x (sub a))
     ;; Evaluated over the dictionary once, here; the code looks it up.
     (define strings (sv-dict x))
     (define hits (make-bytes (vector-length strings) 0))
     (for ([str strings] [i (in-naturals)]) (when (string-contains? str s) (bytes-set! hits i 1)))
     (sv 'bool `(fx= 1 (bytevector-u8-ref ,(lift! g hits) ,(sv-code x))) #f #f #f)]))

;; The code of `x` as a `ty` (converting int to float).
(define (as-type ty x)
  (if (and (eq? ty 'float) (eq? (sv-type x) 'int))
      (if (fixnum? (sv-code x)) (exact->inexact (sv-code x)) `(fixnum->flonum ,(sv-code x)))
      (sv-code x)))

(define (gen-arith op x y)
  (define int? (and (eq? (sv-type x) 'int) (eq? (sv-type y) 'int) (not (eq? op '/))))
  (define-values (a b) (values (sv-code x) (sv-code y)))
  (if int?
      (let ([range (int-range op x y)])
        (sv 'int (list (case op [(+) 'fx+] [(-) 'fx-] [(*) 'fx*] [(div) 'fxdiv] [(mod) 'fxmod]) a b)
            (and range (car range)) (and range (cdr range)) #f))
      (sv 'float (list (case op [(+) 'fl+] [(-) 'fl-] [(*) 'fl*] [(/) 'fl/])
                       (as-type 'float x) (as-type 'float y))
          #f #f #f)))

;; The range of int `x op y`, or #f.
(define (int-range op x y)
  (define-values (a b c d) (values (sv-lo x) (sv-hi x) (sv-lo y) (sv-hi y)))
  (and a b c d
       (case op
         [(+) (cons (+ a c) (+ b d))]
         [(-) (cons (- a d) (- b c))]
         [(*) (let ([ps (list (* a c) (* a d) (* b c) (* b d))]) (cons (apply min ps) (apply max ps)))]
         [(div) (and (= c d) (> c 0) (cons (floor (/ a c)) (floor (/ b c))))]
         [(mod) (and (= c d) (> c 0) (cons 0 (- c 1)))]
         [else #f])))

(define (gen-compare g op ea eb x y)
  (define code
    (cond
      [(eq? (sv-type x) 'str)
       ;; Against a constant: compare codes, looked up in the dictionary now.
       (define const-side (cond [(eq? (expr-node eb) 'const) (car (expr-args eb))]
                                [(eq? (expr-node ea) 'const) (car (expr-args ea))]
                                [else #f]))
       (define var-side (if (eq? (expr-node eb) 'const) x y))
       (cond
         [const-side
          (define i (for/first ([s (sv-dict var-side)] [i (in-naturals)] #:when (string=? s const-side)) i))
          (define eq (if i `(fx= ,(sv-code var-side) ,i) #f))
          (if (eq? op '==) eq `(not ,eq))]
         [(eq? (sv-dict x) (sv-dict y))
          (define eq `(fx= ,(sv-code x) ,(sv-code y)))
          (if (eq? op '==) eq `(not ,eq))]
         [else (raise-user-error "comparing strings from different columns is not supported")])]
      [(memq (sv-type x) '(bool))
       (define eq `(eq? ,(sv-code x) ,(sv-code y)))
       (if (eq? op '==) eq `(not ,eq))]
      [(or (eq? (sv-type x) 'float) (eq? (sv-type y) 'float))
       (define (f s) (as-type 'float s))
       (case op
         [(<) `(fl< ,(f x) ,(f y))] [(<=) `(fl<= ,(f x) ,(f y))]
         [(>) `(fl> ,(f x) ,(f y))] [(>=) `(fl>= ,(f x) ,(f y))]
         [(==) `(fl= ,(f x) ,(f y))] [(!=) `(not (fl= ,(f x) ,(f y)))])]
      [else ; ints and row ids
       (define-values (a b) (values (sv-code x) (sv-code y)))
       (case op
         [(<) `(fx< ,a ,b)] [(<=) `(fx<= ,a ,b)] [(>) `(fx> ,a ,b)] [(>=) `(fx>= ,a ,b)]
         [(==) `(fx= ,a ,b)] [(!=) `(not (fx= ,a ,b))])]))
  (sv 'bool code #f #f #f))

;; --- Keys ----------------------------------------------------------------------
;; A key plan packs key components into one fixnum, mixed-radix, from each
;; component's range. It keeps the components' types and dictionaries so
;; unpacked keys are values like any other.

(struct plan (parts total))          ; parts: (list (list type lo width dict) ...)
(define dense-limit 65536)           ; key domains up to this index arrays

(define (key-plan svs)
  (define parts
    (for/list ([s svs])
      (case (sv-type s)
        [(float) (raise-user-error "grouping or indexing by a float is not supported")]
        [(bool) (list 'bool 0 2 #f)]
        [else
         (unless (and (sv-lo s) (sv-hi s))
           (raise-user-error "this key has no known range, so it cannot be packed"))
         (list (sv-type s) (sv-lo s) (+ 1 (- (sv-hi s) (sv-lo s))) (sv-dict s))])))
  (define total (for/product ([p parts]) (caddr p)))
  (when (> total (expt 2 60)) (raise-user-error "key domain too large to pack into a fixnum"))
  (plan parts total))

(define (dense? p) (<= (plan-total p) dense-limit))

;; Code for the packed key, and code that holds iff every component is in
;; the plan's range (#t when that is known statically).
(define (pack-code p svs)
  (for/fold ([acc 0] [ok #t]) ([s svs] [part (plan-parts p)])
    (match-define (list ty lo width _) part)
    (define c (if (eq? ty 'bool) `(if ,(sv-code s) 1 0) (sv-code s)))
    (define in-range?
      (or (eq? ty 'bool)
          (and (sv-lo s) (sv-hi s) (<= lo (sv-lo s)) (< (sv-hi s) (+ lo width)))))
    (values `(fx+ (fx* ,acc ,width) (fx- ,c ,lo))
            (if in-range? ok `(and ,ok (fx<= ,lo ,c ,(+ lo width -1)))))))

;; Binds the components of packed key `code` and calls (body svs).
(define (unpack g p code body)
  (define vars (for/list ([_ (plan-parts p)]) (fresh g 'key)))
  (define-values (binds _)
    (for/fold ([binds '()] [rest code]) ([part (reverse (plan-parts p))] [x (reverse vars)])
      (match-define (list ty lo width _) part)
      (define r (fresh g 'p))
      (values (append binds
                      (list (list r rest)
                            (list x (if (eq? ty 'bool)
                                        `(fx= 1 (fxremainder ,r ,width))
                                        `(fx+ ,lo (fxremainder ,r ,width))))))
              `(fxquotient ,r ,width))))
  `(let* ,binds
     ,(body (for/list ([part (plan-parts p)] [x vars])
              (match-define (list ty lo width dict) part)
              (if (eq? ty 'bool) (sv 'bool x #f #f #f) (sv ty x lo (+ lo width -1) dict))))))

;; --- reduce --------------------------------------------------------------------

;; Replaces each aggregate call in `e` by a slot, collecting distinct calls.
;; avg(e) becomes sum(e) / count, and every count is the group's count of
;; values (slot 'count, column 0), so equal sums and counts are shared.
(define (lift-aggs e slots)
  (define (slot-of agg)
    (expr 'slot (list (or (index-of (unbox slots) agg)
                          (begin (set-box! slots (append (unbox slots) (list agg)))
                                 (sub1 (length (unbox slots))))))
          (expr-type agg)))
  (match* ((expr-node e) (expr-args e))
    [('agg (list 'count _)) (expr 'count '() '(int))]
    [('agg (list 'avg a))
     (expr 'arith (list '/ (slot-of (expr 'agg (list 'sum a) (expr-type a))) (expr 'count '() '(int)))
           '(float))]
    [('agg _) (slot-of e)]
    [(node args)
     (expr node (map (lambda (a) (if (expr? a) (lift-aggs a slots) a)) args) (expr-type e))]))

;; Accumulator columns of one slot: (list (list kind init) ...), kind fx/fl.
(define (slot-columns op ty)
  (define fx? (memq ty '(int)))
  (case op
    [(sum) (list (if fx? '(fx 0) '(fl 0.0)))]
    [(min) (list (if fx? `(fx ,most-positive-fixnum) '(fl +inf.0)))]
    [(max) (list (if fx? `(fx ,most-negative-fixnum) '(fl -inf.0)))]))

(define (drive-reduce g a outs k)
  (define slots (box '()))
  (define outs* (map (lambda (e) (lift-aggs e slots)) outs))
  (define slot-list (unbox slots))
  ;; Column 0 counts each group's values; the slots' columns follow.
  (define layout
    (cons '(fx 0)
          (append* (for/list ([s slot-list])
                     (match-define (list op arg) (expr-args s))
                     (slot-columns op (car (expr-type arg)))))))
  (define fx-cols (for/list ([c layout] #:when (eq? (car c) 'fx)) c))
  (define fl-cols (for/list ([c layout] #:when (eq? (car c) 'fl)) c))
  ;; Each layout column's (kind . index among its kind).
  (define where
    (for/fold ([acc '()] [nfx 0] [nfl 0] #:result (reverse acc)) ([c layout])
      (if (eq? (car c) 'fx)
          (values (cons (cons 'fx nfx) acc) (add1 nfx) nfl)
          (values (cons (cons 'fl nfl) acc) nfx (add1 nfl)))))
  (define t (fresh g 'groups))
  (define col-vars (for/list ([_ layout]) (fresh g 'acc)))
  ;; In a table, a group's columns are fetched after the group is found
  ;; (finding it may grow them).
  (define (table-cols)
    (for/list ([w where] [v col-vars])
      (list v (if (eq? (car w) 'fx) `(table-fx-col ,t ,(cdr w)) `(table-fl-col ,t ,(cdr w))))))
  (define the-plan #f)
  ;; The loop is generated first: it fixes the key plan, which decides the
  ;; storage (arrays or a table) declared around it.
  (define loop
    (drive g a
      (lambda (x y)
        (set! the-plan (or the-plan (key-plan x)))
        (define-values (key _) (pack-code the-plan x))
        (define gv (fresh g 'g))
        (define args (for/list ([s slot-list])
                       (match-define (list _ arg) (expr-args s))
                       (gen-expr g arg y '())))
        (if (dense? the-plan)
            `(let ([,gv ,key]) ,@(accumulate gv col-vars slot-list args) #f)
            `(let* ([,gv (table-slot! ,t ,key)] ,@(table-cols))
               ,@(accumulate gv col-vars slot-list args)
               #f)))))
  (define p (or the-plan (plan '() 1)))
  (define gi (fresh g 'g))
  ;; Emits group gi, whose packed key is `key`.
  (define (emit key)
    (let-svs g (append (finish gi col-vars slot-list)
                       (list (sv 'int `(fxvector-ref ,(car col-vars) ,gi) 1 #f #f)))
      (lambda (results)
        (let-svs g (map (lambda (e) (gen-expr g e '() results)) outs*)
          (lambda (vals) (unpack g p key (lambda (ks) (k ks vals))))))))
  (if (dense? p)
      `(let ,(for/list ([c layout] [v col-vars])
               (list v (if (eq? (car c) 'fx)
                           `(make-fxvector ,(plan-total p) ,(cadr c))
                           `(make-flvector ,(plan-total p) ,(cadr c)))))
         ,loop
         (do ([,gi 0 (fx+ ,gi 1)]) ((fx= ,gi ,(plan-total p)) #f)
           (unless (fx= 0 (fxvector-ref ,(car col-vars) ,gi)) ,(emit gi))))
      `(let ([,t (make-table* ',(map cadr fx-cols) ',(map cadr fl-cols))])
         ,loop
         (let* ,(table-cols)
           (do ([,gi 0 (fx+ ,gi 1)]) ((fx= ,gi (table-count ,t)) #f)
             ,(emit `(table-key ,t ,gi)))))))

(define (accumulate gv vars slot-list args)
  ;; vars: column 0 is the group count, then each slot's columns in order.
  (define (upd v kind f) `(,(if (eq? kind 'fx) 'fxvector-set! 'flvector-set!) ,v ,gv
                           ,(f `(,(if (eq? kind 'fx) 'fxvector-ref 'flvector-ref) ,v ,gv))))
  (define-values (code _)
    (for/fold ([code (list (upd (car vars) 'fx (lambda (old) `(fx+ ,old 1))))]
               [vs (cdr vars)])
              ([s slot-list] [arg args])
      (match-define (list op e) (expr-args s))
      (define fx? (eq? (sv-type arg) 'int))
      (define kind (if fx? 'fx 'fl))
      (define x (sv-code arg))
      (case op
        [(sum) (values (append code (list (upd (car vs) kind (lambda (old) `(,(if fx? 'fx+ 'fl+) ,old ,x)))))
                       (cdr vs))]
        [(min max) (values (append code (list (upd (car vs) kind
                                                   (lambda (old) `(,(if fx? (if (eq? op 'min) 'fxmin 'fxmax)
                                                                        (if (eq? op 'min) 'flmin 'flmax))
                                                                   ,old ,x)))))
                           (cdr vs))])))
  code)

;; Each slot's result for group gv, as components.
(define (finish gv vars slot-list)
  (let loop ([slots slot-list] [vs (cdr vars)])
    (if (null? slots)
        '()
        (match-let ([(list op e) (expr-args (car slots))])
          (define fx? (eq? (car (expr-type e)) 'int))
          (define (ref v kind) `(,(if (eq? kind 'fx) 'fxvector-ref 'flvector-ref) ,v ,gv))
          (case op
            [(sum min max)
             (cons (sv (if fx? 'int 'float) (ref (car vs) (if fx? 'fx 'fl)) #f #f #f)
                   (loop (cdr slots) (cdr vs)))])))))

;; --- collect: indexes ---------------------------------------------------------

;; plan: the key plan; vals: the value components' (type lo hi dict); heads:
;; the variable of the head array (dense) or the table; chain: its variable.
(struct index (plan vals heads chain))

;; The layout of r's index, generating its build into the prelude the first
;; time it is needed.
(define (index-for g r)
  (hash-ref (gen-indexes g) r
    (lambda ()
      (define a (car (rel-args r)))
      (define heads (fresh g 'heads))
      (define chain (fresh g 'chain))
      (define val-types (rel-val a))
      (define kinds (for/list ([ty val-types]) (if (eq? ty 'float) 'fl 'fx)))
      (define (kind-index i) (for/sum ([k (take kinds i)]) (if (eq? k (list-ref kinds i)) 1 0)))
      (define the-plan #f)
      (define the-vals #f)
      (define build
        (drive g a
          (lambda (x y)
            (set! the-plan (or the-plan (key-plan x)))
            (set! the-vals (or the-vals (map (lambda (s) (list (sv-type s) (sv-lo s) (sv-hi s) (sv-dict s))) y)))
            (define-values (key ok) (pack-code the-plan x))
            (define c (fresh g 'cell))
            (define slot (fresh g 'slot))
            `(let* ([,slot ,(if (dense? the-plan) key `(table-slot! ,heads ,key))]
                    [,c (chain-add! ,chain ,(if (dense? the-plan)
                                                `(fxvector-ref ,heads ,slot)
                                                `(fxvector-ref (table-fx-col ,heads 0) ,slot)))])
               ,(if (dense? the-plan)
                    `(fxvector-set! ,heads ,slot ,c)
                    `(fxvector-set! (table-fx-col ,heads 0) ,slot ,c))
               ,@(for/list ([s y] [kind kinds] [i (in-naturals)])
                   `(,(if (eq? kind 'fx) 'fxvector-set! 'flvector-set!)
                     (,(if (eq? kind 'fx) 'chain-fx-col 'chain-fl-col) ,chain ,(kind-index i))
                     ,c ,(if (eq? (sv-type s) 'bool) `(if ,(sv-code s) 1 0) (sv-code s))))
               #f))))
      (define p (or the-plan (plan '() 1)))
      (define n-fx (count (lambda (k) (eq? k 'fx)) kinds))
      (add-prelude! g chain `(make-chain* ,n-fx ,(- (length kinds) n-fx)))
      (add-prelude! g heads (if (dense? p) `(make-fxvector ,(plan-total p) -1) `(make-table* '(-1) '())))
      (add-prelude! g (fresh g 'built) `(begin ,build #t))
      (define idx (index p (or the-vals (map (lambda (ty) (list ty #f #f #f)) val-types)) heads chain))
      (hash-set! (gen-indexes g) r idx)
      idx)))

;; The values in the chain from cell `head`, each passed to k.
(define (chain-code g idx head k)
  (define c (fresh g 'cell))
  (define lp (fresh g 'next))
  (define kinds (for/list ([v (index-vals idx)]) (if (eq? (car v) 'float) 'fl 'fx)))
  (define vals
    (for/list ([v (index-vals idx)] [kind kinds] [i (in-naturals)])
      (match-define (list ty lo hi dict) v)
      (define j (for/sum ([k (take kinds i)]) (if (eq? k kind) 1 0)))
      (define code `(,(if (eq? kind 'fx) 'fxvector-ref 'flvector-ref)
                     (,(if (eq? kind 'fx) 'chain-fx-col 'chain-fl-col) ,(index-chain idx) ,j) ,c))
      (sv ty (if (eq? ty 'bool) `(fx= 1 ,code) code) lo hi dict)))
  `(let ,lp ([,c ,head])
     (if (fx= ,c -1) #f
         (or ,(let-svs g vals k)
             (,lp (fxvector-ref (chain-next ,(index-chain idx)) ,c))))))

(define (probe-index g idx xs k)
  (define p (index-plan idx))
  (define-values (key ok) (pack-code p xs))
  (define kv (fresh g 'key))
  (define s (fresh g 'slot))
  (define heads (index-heads idx))
  `(if ,ok
       (let ([,kv ,key])
         ,(if (dense? p)
              (chain-code g idx `(fxvector-ref ,heads ,kv) k)
              `(let ([,s (table-find ,heads ,kv)])
                 (if (fx= ,s -1) #f ,(chain-code g idx `(fxvector-ref (table-fx-col ,heads 0) ,s) k)))))
       #f))

(define (drive-index g idx k)
  (define p (index-plan idx))
  (define heads (index-heads idx))
  (define s (fresh g 'slot))
  (if (dense? p)
      `(do ([,s 0 (fx+ ,s 1)]) ((fx= ,s ,(plan-total p)) #f)
         ,(unpack g p s (lambda (key) (chain-code g idx `(fxvector-ref ,heads ,s) (lambda (v) (k key v))))))
      `(do ([,s 0 (fx+ ,s 1)]) ((fx= ,s (table-count ,heads)) #f)
         ,(unpack g p `(table-key ,heads ,s)
                  (lambda (key) (chain-code g idx `(fxvector-ref (table-fx-col ,heads 0) ,s)
                                            (lambda (v) (k key v))))))))

;; --- Queries ---------------------------------------------------------------------

;; The generated lambda for r's pairs, and its constants: it returns a list
;; of vectors, key components then value components.
(define (generate r)
  (unless (rel-drive? r) (raise-user-error "this relation can only be looked up, not enumerated"))
  (define g (gen '() '() (make-hasheq) 0))
  (define out (fresh g 'out))
  (define (result s)
    (if (eq? (sv-type s) 'str) `(vector-ref ,(lift! g (sv-dict s)) ,(sv-code s)) (sv-code s)))
  (define main
    (drive g r (lambda (x y) `(begin (set! ,out (cons (vector ,@(map result (append x y))) ,out)) #f))))
  (define consts (reverse (gen-consts g)))
  (define env (fresh g 'env))
  (values
   `(lambda (,env)
      (let ()
        ,@runtime-defs
        (let* (,@(for/list ([c consts] [i (in-naturals)]) `[,(cdr c) (vector-ref ,env ,i)])
               ,@(gen-prelude g)
               [,out '()])
          ,main
          (reverse ,out))))
   (list->vector (map car consts))))

(define (seconds-since t0) (/ (- (current-inexact-milliseconds) t0) 1000.0))

;; r's pairs, as a list of vectors (key components, then value components).
(define (query-rows r)
  (define t0 (current-inexact-milliseconds))
  (define-values (code consts) (generate r))
  (define t1 (current-inexact-milliseconds))
  (define proc (vm-eval `(parameterize ([optimize-level 3]) (compile ',code))))
  (define t2 (current-inexact-milliseconds))
  (define rows (proc consts))
  (last-timings (list (/ (- t1 t0) 1000.0) (/ (- t2 t1) 1000.0) (seconds-since t2)))
  rows)

;; The generated code for r, for reading.
(define (explain r)
  (define-values (code _) (generate r))
  `(lambda ,(cadr code) ,(last (caddr code))))
