#!chezscheme
;;; Small helpers for the harness and the queries' output formatting.

(library (prela runtime)
  (export now fmt2 fmt-date string-join string-contains?)
  (import (chezscheme))

  (define (now)
    (let ([t (current-time 'time-monotonic)])
      (+ (time-second t) (/ (time-nanosecond t) 1e9))))

  ;; C's printf("%.2f", x): the exact binary value rounded to two decimals,
  ;; ties to even (a tie can only happen when the value is exact).
  (define (fmt2 x)
    (let* ([q (exact x)]
           [cents (round (* 100 (abs q)))]
           [frac (number->string (remainder cents 100))])
      (string-append (if (or (< q 0) (eqv? x -0.0)) "-" "")
                     (number->string (quotient cents 100)) "."
                     (if (= (string-length frac) 1) (string-append "0" frac) frac))))

  ;; yyyymmdd → "yyyy-mm-dd".
  (define (fmt-date d)
    (format "~4,'0d-~2,'0d-~2,'0d" (quotient d 10000) (remainder (quotient d 100) 100) (remainder d 100)))

  (define (string-join strs sep)
    (if (null? strs) ""
        (apply string-append (car strs)
               (apply append (map (lambda (s) (list sep s)) (cdr strs))))))

  (define (string-contains? s pat)
    (let ([n (string-length s)] [m (string-length pat)])
      (let loop ([i 0])
        (and (<= (+ i m) n)
             (or (let match ([j 0])
                   (or (= j m)
                       (and (char=? (string-ref s (+ i j)) (string-ref pat j)) (match (+ j 1)))))
                 (loop (+ i 1)))))))
  )
