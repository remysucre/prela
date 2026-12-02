#!chezscheme
;;; The hash table staged code builds: fixnum keys (composite keys are
;;; packed into one fixnum by the generated code), open addressing with
;;; linear probing, and groups numbered densely in first-seen order.
;;;
;;; Each group's payload lives in columns the table owns and grows with
;;; it: `fl` flvectors (initialized to 0.0) and `fx` fxvectors (initialized
;;; to the given values), indexed by group number. Generated code
;;; accumulates straight into them, so no per-group state is boxed.
;;;
;;; A multi-valued index (what `:collect()` builds) is a table whose one fx
;;; column is the head of each group's value chain, plus a `chain` of
;;; (next, value) pairs held in parallel vectors.

(library (staged table)
  (export make-table table-slot! table-find table-count table-key
          table-fl table-fx
          make-chain chain-add! chain-next chain-fl)
  (import (chezscheme))

  (define-record-type table
    (fields (mutable keys)     ; fxvector, capacity entries, -1 = empty
            (mutable groups)   ; fxvector, capacity entries: slot → group
            (mutable bits)     ; log2 capacity
            (mutable count)    ; groups so far
            (mutable gkeys)    ; fxvector: group → key
            fl-cols fx-cols fx-inits) ; vectors of payload columns, fx initials
    (protocol
      (lambda (new)
        (lambda (n-fl fx-inits)
          (let ([cap 1024])
            (new (make-fxvector cap -1) (make-fxvector cap 0) 10 0 (make-fxvector cap 0)
                 (list->vector (map (lambda (_) (make-flvector cap 0.0)) (iota n-fl)))
                 (list->vector (map (lambda (x) (make-fxvector cap x)) fx-inits))
                 (list->vector fx-inits)))))))

  (define (table-fl t i) (vector-ref (table-fl-cols t) i))
  (define (table-fx t i) (vector-ref (table-fx-cols t) i))
  (define (table-key t g) (fxvector-ref (table-gkeys t) g))

  (define (hash key bits)
    (fxsrl (fxand (fx*/wraparound key #x9E3779B97F4A7C1) (greatest-fixnum)) (fx- 60 bits)))

  ;; The slot holding `key`, or the empty slot where it would go.
  (define (probe keys bits key)
    (let ([mask (fx- (fxsll 1 bits) 1)])
      (let loop ([i (hash key bits)])
        (let ([k (fxvector-ref keys i)])
          (if (or (fx= k key) (fx= k -1)) i (loop (fxand (fx+ i 1) mask)))))))

  ;; Key's group, or -1.
  (define (table-find t key)
    (let* ([keys (table-keys t)] [i (probe keys (table-bits t) key)])
      (if (fx= (fxvector-ref keys i) -1) -1 (fxvector-ref (table-groups t) i))))

  ;; Key's group, made if it is new.
  (define (table-slot! t key)
    (let* ([keys (table-keys t)] [i (probe keys (table-bits t) key)])
      (if (fx= (fxvector-ref keys i) key)
          (fxvector-ref (table-groups t) i)
          (let ([g (table-count t)])
            (fxvector-set! keys i key)
            (fxvector-set! (table-groups t) i g)
            (table-count-set! t (fx+ g 1))
            (when (fx= g (fxvector-length (table-gkeys t))) (grow-payload! t))
            (fxvector-set! (table-gkeys t) g key)
            (when (fx> (fx* 2 (fx+ g 1)) (fxvector-length keys)) (rehash! t))
            g))))

  (define (grow-fx v init)
    (let* ([n (fxvector-length v)] [w (make-fxvector (fx* 2 n) init)])
      (do ([i 0 (fx+ i 1)]) ((fx= i n) w) (fxvector-set! w i (fxvector-ref v i)))))

  (define (grow-fl v)
    (let* ([n (flvector-length v)] [w (make-flvector (fx* 2 n) 0.0)])
      (do ([i 0 (fx+ i 1)]) ((fx= i n) w) (flvector-set! w i (flvector-ref v i)))))

  (define (grow-payload! t)
    (table-gkeys-set! t (grow-fx (table-gkeys t) 0))
    (let ([fl (table-fl-cols t)] [fx (table-fx-cols t)] [inits (table-fx-inits t)])
      (do ([j 0 (fx+ j 1)]) ((fx= j (vector-length fl)))
        (vector-set! fl j (grow-fl (vector-ref fl j))))
      (do ([j 0 (fx+ j 1)]) ((fx= j (vector-length fx)))
        (vector-set! fx j (grow-fx (vector-ref fx j) (vector-ref inits j))))))

  (define (rehash! t)
    (let* ([old-keys (table-keys t)] [old-groups (table-groups t)]
           [bits (fx+ (table-bits t) 1)] [cap (fxsll 1 bits)]
           [keys (make-fxvector cap -1)] [groups (make-fxvector cap 0)])
      (do ([i 0 (fx+ i 1)]) ((fx= i (fxvector-length old-keys)))
        (let ([k (fxvector-ref old-keys i)])
          (unless (fx= k -1)
            (let ([j (probe keys bits k)])
              (fxvector-set! keys j k)
              (fxvector-set! groups j (fxvector-ref old-groups i))))))
      (table-keys-set! t keys)
      (table-groups-set! t groups)
      (table-bits-set! t bits)))

  ;; A chain of (next, value) cells for multi-valued indexes; -1 ends one.
  (define-record-type chain (fields (mutable next) (mutable fl) (mutable count))
    (protocol (lambda (new) (lambda () (new (make-fxvector 1024 -1) (make-flvector 1024 0.0) 0)))))

  ;; Pushes `x` onto the chain starting at `head`; returns the new head.
  (define (chain-add! c head x)
    (let ([i (chain-count c)])
      (when (fx= i (fxvector-length (chain-next c)))
        (chain-next-set! c (grow-fx (chain-next c) -1))
        (chain-fl-set! c (grow-fl (chain-fl c))))
      (fxvector-set! (chain-next c) i head)
      (flvector-set! (chain-fl c) i x)
      (chain-count-set! c (fx+ i 1))
      i))
  )
