;; Q9: product type profit measure.
(lambda (db)
  (define l (rows db 'lineitem))
  (define l-part (fx-col db 'lineitem "part"))
  (define l-supplier (fx-col db 'lineitem "supplier"))
  (define l-order (fx-col db 'lineitem "order"))
  (define extendedprice (fl-col db 'lineitem "extendedprice"))
  (define discount (fl-col db 'lineitem "discount"))
  (define quantity (fl-col db 'lineitem "quantity"))
  (define ps (rows db 'partsupp))
  (define ps-part (fx-col db 'partsupp "part"))
  (define ps-supplier (fx-col db 'partsupp "supplier"))
  (define supplycost (fl-col db 'partsupp "supplycost"))
  (define p-name (str-col db 'part "name"))
  (define o-date (fx-col db 'order "date"))
  (define s-nation (fx-col db 'supplier "nation"))
  (define n-name (str-col db 'nation "name"))

  (define sc
    (collect (select (group-by ps (& (with ps-part (filt p-name (lambda (n) (string-contains? n "green"))))
                                     ps-supplier))
                     supplycost)))
  ;; The sc probe misses on non-green parts, so restricting by it culls most
  ;; of the scan before the group key's navigation; the payload re-probes it.
  (define cost-per-li (select (& l-part l-supplier) sc))
  (define result
    (fold (select (group-by (with l cost-per-li)
                            (& (select (select l-supplier s-nation) n-name)
                               (rmap (select l-order o-date) (lambda (d) (fxquotient d 10000)))))
                  (& (& (& cost-per-li extendedprice) discount) quantity))
          0.0
          (lambda (a v)
            (let ([cost (caaar v)] [e (cdaar v)] [dc (cdar v)] [q (cdr v)])
              (fl+ a (fl- (fl* e (fl- 1.0 dc)) (fl* cost q)))))))

  (string-join
    (map (lambda (row) (format "~a|~a|~a" (caar row) (cdar row) (fmt2 (cdr row))))
         (list-sort (lambda (a b) (or (string<? (caar a) (caar b))
                                      (and (string=? (caar a) (caar b)) (> (cdar a) (cdar b)))))
                    (pairs result)))
    "\n"))
