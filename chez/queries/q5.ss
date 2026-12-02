;; Q5: local supplier volume. The group key does most of the work: a
;; lineitem's supplier nation, if in ASIA and equal to its customer's.
(lambda (db)
  (define l (rows db 'lineitem))
  (define l-order (fx-col db 'lineitem "order"))
  (define l-supplier (fx-col db 'lineitem "supplier"))
  (define extendedprice (fl-col db 'lineitem "extendedprice"))
  (define discount (fl-col db 'lineitem "discount"))
  (define o-date (fx-col db 'order "date"))
  (define o-customer (fx-col db 'order "customer"))
  (define c-nation (fx-col db 'customer "nation"))
  (define s-nation (fx-col db 'supplier "nation"))
  (define n-name (str-col db 'nation "name"))
  (define n-region (fx-col db 'nation "region"))
  (define r-name (str-col db 'region "name"))

  (define nation
    (select (rmap (filt (& (with (select l-supplier s-nation) (eq (select n-region r-name) "ASIA"))
                           (select (select l-order o-customer) c-nation))
                        (lambda (v) (fx= (car v) (cdr v))))
                  car)
            n-name))
  (define result
    (fold (select (group-by (with l (during (select l-order o-date) 19940101 19950101)) nation)
                  (& extendedprice discount))
          0.0
          (lambda (a v) (fl+ a (fl* (car v) (fl- 1.0 (cdr v)))))))

  (string-join
    (map (lambda (row) (format "~a|~a" (car row) (fmt2 (cdr row))))
         (list-sort (lambda (a b) (> (cdr a) (cdr b))) (pairs result)))
    "\n"))
