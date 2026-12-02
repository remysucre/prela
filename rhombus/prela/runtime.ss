;;; The runtime generated query code uses, as Chez definitions spliced into
;;; every generated lambda (so cp0 can inline the small ones).
;;;
;;; A table maps fixnum keys (composite keys are packed into one fixnum by
;;; the generated code) to groups numbered densely in first-seen order,
;;; with open addressing and linear probing. Each group's payload lives in
;;; columns the table owns and grows with it: fxvectors and flvectors with
;;; given initial values, indexed by group number, so accumulators are
;;; never boxed.
;;;
;;; A chain holds the values of a multi-valued index: cells numbered in
;;; insertion order, each with the next cell of its key (or -1) and value
;;; columns, again fxvectors and flvectors.

(define-record-type table
  (fields (mutable keys) (mutable groups) (mutable bits) (mutable count)
          (mutable gkeys) fx fl fx-inits fl-inits))

(define (make-table* fx-inits fl-inits)
  (let ([cap 1024])
    (make-table (make-fxvector cap -1) (make-fxvector cap 0) 10 0 (make-fxvector cap 0)
                (list->vector (map (lambda (x) (make-fxvector cap x)) fx-inits))
                (list->vector (map (lambda (x) (make-flvector cap x)) fl-inits))
                (list->vector fx-inits) (list->vector fl-inits))))

(define (table-fx-col t j) (vector-ref (table-fx t) j))
(define (table-fl-col t j) (vector-ref (table-fl t) j))
(define (table-key t g) (fxvector-ref (table-gkeys t) g))

(define (table-hash key bits)
  (fxsrl (fxand (fx*/wraparound key #x9E3779B97F4A7C1) (greatest-fixnum)) (fx- 60 bits)))

;; The slot holding `key`, or the empty slot where it would go.
(define (table-probe keys bits key)
  (let ([mask (fx- (fxsll 1 bits) 1)])
    (let loop ([i (table-hash key bits)])
      (let ([k (fxvector-ref keys i)])
        (if (or (fx= k key) (fx= k -1)) i (loop (fxand (fx+ i 1) mask)))))))

;; Key's group, or -1.
(define (table-find t key)
  (let* ([keys (table-keys t)] [i (table-probe keys (table-bits t) key)])
    (if (fx= (fxvector-ref keys i) -1) -1 (fxvector-ref (table-groups t) i))))

;; Key's group, made if it is new.
(define (table-slot! t key)
  (let* ([keys (table-keys t)] [i (table-probe keys (table-bits t) key)])
    (if (fx= (fxvector-ref keys i) key)
        (fxvector-ref (table-groups t) i)
        (let ([g (table-count t)])
          (fxvector-set! keys i key)
          (fxvector-set! (table-groups t) i g)
          (table-count-set! t (fx+ g 1))
          (when (fx= g (fxvector-length (table-gkeys t))) (table-grow! t))
          (fxvector-set! (table-gkeys t) g key)
          (when (fx> (fx* 2 (fx+ g 1)) (fxvector-length keys)) (table-rehash! t))
          g))))

(define (grow-fxvector v init)
  (let* ([n (fxvector-length v)] [w (make-fxvector (fx* 2 n) init)])
    (do ([i 0 (fx+ i 1)]) ((fx= i n) w) (fxvector-set! w i (fxvector-ref v i)))))

(define (grow-flvector v init)
  (let* ([n (flvector-length v)] [w (make-flvector (fx* 2 n) init)])
    (do ([i 0 (fx+ i 1)]) ((fx= i n) w) (flvector-set! w i (flvector-ref v i)))))

(define (table-grow! t)
  (table-gkeys-set! t (grow-fxvector (table-gkeys t) 0))
  (let ([fx (table-fx t)] [inits (table-fx-inits t)])
    (do ([j 0 (fx+ j 1)]) ((fx= j (vector-length fx)))
      (vector-set! fx j (grow-fxvector (vector-ref fx j) (vector-ref inits j)))))
  (let ([fl (table-fl t)] [inits (table-fl-inits t)])
    (do ([j 0 (fx+ j 1)]) ((fx= j (vector-length fl)))
      (vector-set! fl j (grow-flvector (vector-ref fl j) (vector-ref inits j))))))

(define (table-rehash! t)
  (let* ([old-keys (table-keys t)] [old-groups (table-groups t)]
         [bits (fx+ (table-bits t) 1)] [cap (fxsll 1 bits)]
         [keys (make-fxvector cap -1)] [groups (make-fxvector cap 0)])
    (do ([i 0 (fx+ i 1)]) ((fx= i (fxvector-length old-keys)))
      (let ([k (fxvector-ref old-keys i)])
        (unless (fx= k -1)
          (let ([j (table-probe keys bits k)])
            (fxvector-set! keys j k)
            (fxvector-set! groups j (fxvector-ref old-groups i))))))
    (table-keys-set! t keys)
    (table-groups-set! t groups)
    (table-bits-set! t bits)))

(define-record-type chain (fields (mutable next) (mutable count) fx fl))

(define (make-chain* n-fx n-fl)
  (make-chain (make-fxvector 1024 -1) 0
              (list->vector (map (lambda (_) (make-fxvector 1024 0)) (iota n-fx)))
              (list->vector (map (lambda (_) (make-flvector 1024 0.0)) (iota n-fl)))))

(define (chain-fx-col c j) (vector-ref (chain-fx c) j))
(define (chain-fl-col c j) (vector-ref (chain-fl c) j))

;; A new cell whose next is `head`; the caller fills in its values.
(define (chain-add! c head)
  (let ([i (chain-count c)])
    (when (fx= i (fxvector-length (chain-next c)))
      (chain-next-set! c (grow-fxvector (chain-next c) -1))
      (let ([fx (chain-fx c)])
        (do ([j 0 (fx+ j 1)]) ((fx= j (vector-length fx)))
          (vector-set! fx j (grow-fxvector (vector-ref fx j) 0))))
      (let ([fl (chain-fl c)])
        (do ([j 0 (fx+ j 1)]) ((fx= j (vector-length fl)))
          (vector-set! fl j (grow-flvector (vector-ref fl j) 0.0)))))
    (fxvector-set! (chain-next c) i head)
    (chain-count-set! c (fx+ i 1))
    i))
