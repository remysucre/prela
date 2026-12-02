;; Q9, staged: what a generator would emit for
;;
;;   local cost = ps:with(ps.part.name:rx("green")):group_by(ps.part & ps.supplier)
;;     :select(ps.supplycost):collect()
;;   local cost_per_li = (l.part & l.supplier):select(cost)
;;   local amount = l.extendedprice * (1 - l.discount) - cost_per_li * l.quantity
;;   l:with(cost_per_li)
;;    :group_by(l.supplier.nation.name & l.order.date // 10000)
;;    :select(amount):sum()
;;
;; Two loops. The first builds `cost`, a multi-valued index keyed by
;; (part, supplier) packed as part * |supplier| + supplier. The second
;; scans lineitem, probes it, and sums into a table keyed by (nation-name
;; code, year) packed as code * 2^16 + year.
(lambda (st)
  (let* ([p-name (str-col st "Part" "name")]
         [ps-part (fx-col st "PartSupp" "part")]
         [ps-supplier (fx-col st "PartSupp" "supplier")]
         [supplycost (fl-col st "PartSupp" "supplycost")]
         [s-nation (fx-col st "Supplier" "nation")]
         [n-supplier (fxvector-length s-nation)]
         [nation-name (dict-col st "Nation" "name")]
         [name-codes (dict-codes nation-name)]
         [o-date (fx-col st "Order" "date")]
         [o-customer (fx-col st "Order" "customer")]   ; holes: dead orders
         [l-part (fx-col st "Lineitem" "part")]
         [l-supplier (fx-col st "Lineitem" "supplier")]
         [l-order (fx-col st "Lineitem" "order")]
         [price (fl-col st "Lineitem" "extendedprice")]
         [discount (fl-col st "Lineitem" "discount")]
         [quantity (fl-col st "Lineitem" "quantity")]
         [green (string->utf8 "green")])
    ;; cost: :collect() of the green parts' supply costs.
    (define cost (make-table 0 '(-1)))
    (define cost-chain (make-chain))
    (define profit (make-table 1 '()))
    (do ([j 0 (fx+ j 1)]) ((fx= j (fxvector-length ps-part)))
      (let ([part (fxvector-ref ps-part j)])
        (when (bytes-contains? p-name part green)
          (let* ([g (table-slot! cost (fx+ (fx* part n-supplier) (fxvector-ref ps-supplier j)))]
                 [heads (table-fx cost 0)])
            (fxvector-set! heads g (chain-add! cost-chain (fxvector-ref heads g)
                                               (flvector-ref supplycost j)))))))
    ;; profit: one pass over lineitem.
    (do ([i 0 (fx+ i 1)]) ((fx= i (fxvector-length l-part)))
      (let* ([supplier (fxvector-ref l-supplier i)]
             [c (table-find cost (fx+ (fx* (fxvector-ref l-part i) n-supplier) supplier))])
        (unless (fx= c -1)
          (let ([order (fxvector-ref l-order i)])
            (unless (fx< (fxvector-ref o-customer order) 0)
              (let* ([year (fxquotient (fxvector-ref o-date order) 10000)]
                     [code (fxvector-ref name-codes (fxvector-ref s-nation supplier))]
                     [g (table-slot! profit (fx+ (fxsll code 16) year))]
                     [revenue (fl* (flvector-ref price i) (fl- 1.0 (flvector-ref discount i)))]
                     [qty (flvector-ref quantity i)]
                     [sums (table-fl profit 0)]
                     [next (chain-next cost-chain)]
                     [costs (chain-fl cost-chain)])
                (let loop ([k (fxvector-ref (table-fx cost 0) c)])
                  (unless (fx= k -1)
                    (flvector-set! sums g (fl+ (flvector-ref sums g)
                                               (fl- revenue (fl* (flvector-ref costs k) qty))))
                    (loop (fxvector-ref next k))))))))))
    ;; Output: sorted by nation name, then year descending.
    (let* ([name-of (lambda (g) (vector-ref (dict-strings nation-name) (fxsrl (table-key profit g) 16)))]
           [year-of (lambda (g) (fxand (table-key profit g) #xffff))]
           [groups (list-sort (lambda (a b)
                                (or (string<? (name-of a) (name-of b))
                                    (and (string=? (name-of a) (name-of b))
                                         (fx> (year-of a) (year-of b)))))
                              (iota (table-count profit)))])
      (string-join
        (map (lambda (g)
               (format "~a|~a|~a" (name-of g) (year-of g)
                       (fmt2 (flvector-ref (table-fl profit 0) g))))
             groups)
        "\n"))))
