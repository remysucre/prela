;; Q1, staged with a dense group array: the packed key's domain is
;; |flag codes| * |status codes| (here 3 * 2), known from the dictionaries,
;; so a generator can index arrays by the key itself instead of hashing it.
;; Otherwise identical to q1.ss.
;;
;; Q1, staged: what a generator would emit for
;;
;;   l:with(l.shipdate:le(19980902)):group_by(l.returnflag & l.status)
;;    :select(l.quantity & l.extendedprice & l.discount & l.tax)
;;    :reduce(function(qty, price, disc, tax) ... end)
;;
;; One loop over lineitem. The group key packs the two dictionary codes
;; into one fixnum; the five sums are flvector columns of the table and
;; the count an fxvector column, all indexed by group number.
(lambda (st)
  (let* ([shipdate (fx-col st "Lineitem" "shipdate")]
         [flag (dict-col st "Lineitem" "returnflag")]
         [status (dict-col st "Lineitem" "status")]
         [flag-codes (dict-codes flag)]
         [status-codes (dict-codes status)]
         [status-card (vector-length (dict-strings status))]
         [quantity (fl-col st "Lineitem" "quantity")]
         [price (fl-col st "Lineitem" "extendedprice")]
         [discount (fl-col st "Lineitem" "discount")]
         [tax (fl-col st "Lineitem" "tax")]
         [n (fxvector-length shipdate)]
         [domain (fx* (vector-length (dict-strings flag)) status-card)]
         [sums (vector (make-flvector domain 0.0) (make-flvector domain 0.0) (make-flvector domain 0.0)
                       (make-flvector domain 0.0) (make-flvector domain 0.0))]
         [counts (make-fxvector domain 0)])
    (do ([i 0 (fx+ i 1)]) ((fx= i n))
      (when (fx<= (fxvector-ref shipdate i) 19980902)
        (let* ([g (fx+ (fx* (fxvector-ref flag-codes i) status-card) (fxvector-ref status-codes i))]
               [qty (flvector-ref quantity i)]
               [p (flvector-ref price i)]
               [disc (flvector-ref discount i)]
               [disc-price (fl* p (fl- 1.0 disc))]
               [charge (fl* disc-price (fl+ 1.0 (flvector-ref tax i)))])
          (let ([c (vector-ref sums 0)]) (flvector-set! c g (fl+ (flvector-ref c g) qty)))
          (let ([c (vector-ref sums 1)]) (flvector-set! c g (fl+ (flvector-ref c g) p)))
          (let ([c (vector-ref sums 2)]) (flvector-set! c g (fl+ (flvector-ref c g) disc)))
          (let ([c (vector-ref sums 3)]) (flvector-set! c g (fl+ (flvector-ref c g) disc-price)))
          (let ([c (vector-ref sums 4)]) (flvector-set! c g (fl+ (flvector-ref c g) charge)))
          (let ([c counts]) (fxvector-set! c g (fx+ (fxvector-ref c g) 1))))))
    ;; Output: one line per group, sorted by (returnflag, status).
    (let* ([flag-of (lambda (g) (vector-ref (dict-strings flag) (fxquotient g status-card)))]
           [status-of (lambda (g) (vector-ref (dict-strings status) (fxremainder g status-card)))]
           [groups (list-sort (lambda (a b)
                                (or (string<? (flag-of a) (flag-of b))
                                    (and (string=? (flag-of a) (flag-of b))
                                         (string<? (status-of a) (status-of b)))))
                              (filter (lambda (g) (fx> (fxvector-ref counts g) 0)) (iota domain)))])
      (string-join
        (map (lambda (g)
               (let* ([sum (lambda (j) (flvector-ref (vector-ref sums j) g))]
                      [count (fxvector-ref counts g)]
                      [avg (lambda (j) (/ (sum j) (fixnum->flonum count)))])
                 (string-join
                   (list (flag-of g) (status-of g)
                         (fmt2 (sum 0)) (fmt2 (sum 1)) (fmt2 (sum 3)) (fmt2 (sum 4))
                         (fmt2 (avg 0)) (fmt2 (avg 1)) (fmt2 (avg 2))
                         (number->string count))
                   "|")))
             groups)
        "\n"))))
