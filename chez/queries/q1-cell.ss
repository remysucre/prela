;; Q1 with the one idiomatic fix: an flvector accumulator per group,
;; updated in place (`fold!`), instead of a fresh state vector per row.
(lambda (db)
  (define l (rows db 'lineitem))
  (define shipdate (fx-col db 'lineitem "shipdate"))
  (define returnflag (str-col db 'lineitem "returnflag"))
  (define status (str-col db 'lineitem "status"))
  (define quantity (fl-col db 'lineitem "quantity"))
  (define extendedprice (fl-col db 'lineitem "extendedprice"))
  (define discount (fl-col db 'lineitem "discount"))
  (define tax (fl-col db 'lineitem "tax"))

  (define grouped
    (fold! (select (group-by (with l (le shipdate 19980902)) (& returnflag status))
                  (& (& (& quantity extendedprice) discount) tax))
          (lambda () (make-flvector 6 0.0))
          (lambda (s v)
            (let* ([q (caaar v)] [e (cdaar v)] [dc (cdar v)] [tx (cdr v)]
                   [dp (fl* e (fl- 1.0 dc))])
              (flvector-set! s 0 (fl+ (flvector-ref s 0) q))
              (flvector-set! s 1 (fl+ (flvector-ref s 1) e))
              (flvector-set! s 2 (fl+ (flvector-ref s 2) dc))
              (flvector-set! s 3 (fl+ (flvector-ref s 3) dp))
              (flvector-set! s 4 (fl+ (flvector-ref s 4) (fl* dp (fl+ 1.0 tx))))
              (flvector-set! s 5 (fl+ (flvector-ref s 5) 1.0))))))

  (define (key<? a b)
    (or (string<? (caar a) (caar b))
        (and (string=? (caar a) (caar b)) (string<? (cdar a) (cdar b)))))
  (string-join
    (map (lambda (row)
           (let* ([s (cdr row)] [n (flvector-ref s 5)])
             (string-join
               (list (caar row) (cdar row)
                     (fmt2 (flvector-ref s 0)) (fmt2 (flvector-ref s 1))
                     (fmt2 (flvector-ref s 3)) (fmt2 (flvector-ref s 4))
                     (fmt2 (/ (flvector-ref s 0) n)) (fmt2 (/ (flvector-ref s 1) n))
                     (fmt2 (/ (flvector-ref s 2) n)) (number->string (flonum->fixnum (flvector-ref s 5))))
               "|")))
         (list-sort key<? (pairs grouped)))
    "\n"))
