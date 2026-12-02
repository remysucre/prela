;; Q18: large volume customer. Every output column is FD'd by the order, so
;; it is attached after the fold.
(lambda (db)
  (define l (rows db 'lineitem))
  (define l-order (fx-col db 'lineitem "order"))
  (define quantity (fl-col db 'lineitem "quantity"))
  (define totalprice (fl-col db 'order "totalprice"))
  (define o-date (fx-col db 'order "date"))
  (define o-customer (fx-col db 'order "customer"))
  (define c-name (str-col db 'customer "name"))

  (define result
    (& (gt (fold (select (group-by l l-order) quantity) 0.0 fl+) 300.0)
       (& (& totalprice o-date) (& (select o-customer c-name) o-customer))))

  ;; A pair is (order . (sum . ((totalprice . date) . (name . customer)))).
  (define (sum r) (cadr r))
  (define (tp r) (car (caddr r)))
  (define (date r) (cdr (caddr r)))
  (define (name r) (car (cdddr r)))
  (define (customer r) (cdr (cdddr r)))
  (define sorted
    (list-sort (lambda (a b) (or (> (tp a) (tp b)) (and (= (tp a) (tp b)) (< (date a) (date b)))))
               (pairs result)))
  (string-join
    (map (lambda (r)
           (format "~a|~a|~a|~a|~a|~a" (name r) (+ 1 (customer r)) (+ 1 (car r))
                   (fmt-date (date r)) (fmt2 (tp r)) (fmt2 (sum r))))
         (list-head sorted (min 100 (length sorted))))
    "\n"))
