;; Q3: shipping priority. The order FD's its date and shippriority, so all
;; three ride in the group key.
(lambda (db)
  (define l (rows db 'lineitem))
  (define shipdate (fx-col db 'lineitem "shipdate"))
  (define l-order (fx-col db 'lineitem "order"))
  (define extendedprice (fl-col db 'lineitem "extendedprice"))
  (define discount (fl-col db 'lineitem "discount"))
  (define o-date (fx-col db 'order "date"))
  (define o-customer (fx-col db 'order "customer"))
  (define shippriority (fx-col db 'order "shippriority"))
  (define mktsegment (str-col db 'customer "mktsegment"))

  (define revenue
    (fold (select (group-by (with l (& (& (gt shipdate 19950315)
                                          (lt (select l-order o-date) 19950315))
                                       (eq (select (select l-order o-customer) mktsegment) "BUILDING")))
                            (& (& l-order (select l-order o-date)) (select l-order shippriority)))
                  (& extendedprice discount))
          0.0
          (lambda (a v) (fl+ a (fl* (car v) (fl- 1.0 (cdr v)))))))

  (define sorted
    (list-sort (lambda (a b) (or (> (cdr a) (cdr b))
                                 (and (= (cdr a) (cdr b)) (< (cdaar a) (cdaar b)))))
               (pairs revenue)))
  (string-join
    (map (lambda (row)
           (format "~a|~a|~a|~a" (+ 1 (caaar row)) (fmt2 (cdr row)) (fmt-date (cdaar row)) (cdar row)))
         (list-head sorted (min 10 (length sorted))))
    "\n"))
