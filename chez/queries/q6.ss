;; Q6: forecasting revenue change.
(lambda (db)
  (define l (rows db 'lineitem))
  (define shipdate (fx-col db 'lineitem "shipdate"))
  (define discount (fl-col db 'lineitem "discount"))
  (define quantity (fl-col db 'lineitem "quantity"))
  (define extendedprice (fl-col db 'lineitem "extendedprice"))

  (fmt2
    (fold-flat
      (select (with l (& (& (during shipdate 19940101 19950101)
                            (between discount 0.05 0.07))
                         (lt quantity 24.0)))
              (& extendedprice discount))
      0.0
      (lambda (acc v) (fl+ acc (fl* (car v) (cdr v)))))))
