;;; Harness for the staged queries:
;;;   cd chez && scheme -q --libdirs . --script staged/run.ss [--level N] q1 q9
;;;
;;; Each staged/<q>.ss is a `(lambda (store) ...)` as a generator would
;;; emit it. It is compiled with `compile` at Chez's default cp0 settings,
;;; run once (which loads the columns it uses), then run --iters more times.
;;; Load time is reported apart from the first run's query time.

(import (chezscheme) (staged store) (prela runtime))

(define here
  (let ([dir (path-parent (car (command-line)))])
    (if (path-absolute? dir) dir (string-append (current-directory) "/" dir))))
(define root (path-parent (path-parent here)))   ; the prela checkout

(define level 3)
(define iters 5)
(define names
  (let loop ([args (cdr (command-line))] [names '()])
    (cond [(null? args) (reverse names)]
          [(string=? (car args) "--level") (set! level (string->number (cadr args))) (loop (cddr args) names)]
          [(string=? (car args) "--iters") (set! iters (string->number (cadr args))) (loop (cddr args) names)]
          [else (loop (cdr args) (cons (car args) names))])))

(define env (environment '(chezscheme) '(staged store) '(staged table) '(prela runtime)))
(define st (open-store (string-append root "/cache")))

;; "q1-dense" is a variant of q1: ("q1" "dense").
(define (split-name name)
  (let loop ([i 0])
    (cond [(= i (string-length name)) (list name)]
          [(char=? (string-ref name i) #\-) (list (substring name 0 i) (substring name (+ i 1) (string-length name)))]
          [else (loop (+ i 1))])))

(define (trim s)
  (let loop ([n (string-length s)])
    (if (and (> n 0) (char-whitespace? (string-ref s (- n 1)))) (loop (- n 1)) (substring s 0 n))))

;; (values result seconds bytes-allocated)
(define (measure thunk)
  (collect)
  (let* ([s0 (statistics)] [t0 (now)] [r (thunk)] [t1 (now)])
    (values r (- t1 t0) (sstats-bytes (sstats-difference (statistics) s0)))))

(printf "optimize-level ~a, default cp0\n" level)
(printf "~5a ~4a ~9a ~9a ~9a ~9a ~10a\n" "query" "ok" "compile" "load" "first" "best" "alloc/run")
(for-each
  (lambda (name)
    (let ([expr (with-input-from-file (format "~a/~a.ss" here name) read)])
      (let*-values ([(proc compile-s _a)
                     (measure (lambda () (parameterize ([optimize-level level]) (compile expr env))))]
                    [(load0) (store-load-seconds st)]
                    [(out first-s _b) (measure (lambda () (proc st)))]
                    [(load-s) (- (store-load-seconds st) load0)])
        (let loop ([i 0] [best +inf.0] [alloc 0])
          (if (< i iters)
              (let-values ([(_ s bytes) (measure (lambda () (proc st)))])
                (loop (+ i 1) (min best s) bytes))
              (let* ([want (format "~a/rust/dyn/queries/tpch/~a.out" root (car (split-name name)))]
                     [ok (string=? (trim (call-with-input-file want get-string-all)) (trim out))])
                (printf "~5a ~4a ~8,4fs ~8,4fs ~8,4fs ~8,4fs ~8,1fMB\n"
                        name (if ok "ok" "DIFF") compile-s load-s (- first-s load-s) best (/ alloc 1e6))
                (unless ok (printf "~a\n" out))))))))
  names)
