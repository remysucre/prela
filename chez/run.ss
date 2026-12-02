;;; The harness: scheme --libdirs chez --script chez/run.ss [options] q1 q6 ...
;;;
;;;   --level N   optimize-level for compiling queries (default 3, unsafe)
;;;   --iters N   timed runs after the first (default 5; best is reported)
;;;   --cp0 S E P raise cp0-score-limit to S and cp0-effort-limit to E, and
;;;               run cp0 P times (Chez's defaults: 20, 200, 2)
;;;   --show      write each query's cp0 output (expand/optimize) to
;;;               chez/out/<q>.expanded.ss, to check what got inlined
;;;
;;; Each query (queries/<q>.ss) is a `(lambda (db) ...)` returning its output
;;; string. It is spliced after the combinator definitions (prela/engine.ss)
;;; into one expression, compiled with `compile`, and run against the
;;; database; the output is checked against rust/dyn/queries/tpch/<q>.out.

(import (chezscheme) (prela db) (prela runtime))

(define here
  (let ([dir (path-parent (car (command-line)))])
    (cond [(string=? dir "") (current-directory)]
          [(path-absolute? dir) dir]
          [else (string-append (current-directory) "/" dir)])))
(define root (path-parent here))   ; the prela checkout
(define (in-here . parts) (apply string-append here "/" parts))

(define (read-forms path)
  (with-input-from-file path
    (lambda () (let loop ([acc '()]) (let ([x (read)]) (if (eof-object? x) (reverse acc) (loop (cons x acc))))))))

(define (trim s)
  (let loop ([n (string-length s)])
    (if (and (> n 0) (char-whitespace? (string-ref s (- n 1)))) (loop (- n 1)) (substring s 0 n))))

;; "q1-cell" is a variant of q1, checked against q1.out.
(define (base-name name)
  (let loop ([i 0])
    (cond [(= i (string-length name)) name]
          [(char=? (string-ref name i) #\-) (substring name 0 i)]
          [else (loop (+ i 1))])))

(define (read-file path) (call-with-input-file path get-string-all))

;; Options.
(define level 3)
(define iters 5)
(define show? #f)
(define cp0-knobs #f)   ; (score effort passes), or #f for Chez's defaults
(define names
  (let loop ([args (cdr (command-line))] [names '()])
    (cond
      [(null? args) (reverse names)]
      [(string=? (car args) "--level") (set! level (string->number (cadr args))) (loop (cddr args) names)]
      [(string=? (car args) "--iters") (set! iters (string->number (cadr args))) (loop (cddr args) names)]
      [(string=? (car args) "--show") (set! show? #t) (loop (cdr args) names)]
      [(string=? (car args) "--cp0")
       (set! cp0-knobs (map string->number (list (cadr args) (caddr args) (cadddr args))))
       (loop (cddddr args) names)]
      [else (loop (cdr args) (cons (car args) names))])))

(define (with-knobs thunk)
  (parameterize ([optimize-level level])
    (if cp0-knobs
        (apply (lambda (score effort passes)
                 (parameterize ([cp0-score-limit score] [cp0-effort-limit effort]
                                [run-cp0 (lambda (cp0 x)
                                           (let loop ([x x] [i 0]) (if (= i passes) x (loop (cp0 x) (+ i 1)))))])
                   (thunk)))
               cp0-knobs)
        (thunk))))

(define env (environment '(chezscheme) '(prela db) '(prela runtime)))
(define engine (read-forms (in-here "prela/engine.ss")))

;; (values result seconds bytes-allocated gc-seconds)
(define (measure thunk)
  (collect)
  (let* ([s0 (statistics)] [t0 (now)] [r (thunk)] [t1 (now)]
         [d (sstats-difference (statistics) s0)])
    (values r (- t1 t0) (sstats-bytes d)
            (let ([g (sstats-gc-real d)]) (+ (time-second g) (/ (time-nanosecond g) 1e9))))))

(define db
  (let ([schema (with-input-from-file (in-here "schema/tpch.ss") read)])
    (open-db (string-append root "/cache") schema)))
(collect (collect-maximum-generation))
(printf "load: ~,3fs (all TPC-H columns)   optimize-level ~a\n" (db-load-seconds db) level)
(printf "~5a ~4a ~9a ~9a ~9a ~10a ~8a\n" "query" "ok" "compile" "first" "best" "alloc/run" "gc/run")

(for-each
  (lambda (name)
    (let* ([query (car (read-forms (in-here "queries/" name ".ss")))]
           [expr `(let () ,@engine ,query)])
      (when show?
        (unless (file-directory? (in-here "out")) (mkdir (in-here "out")))
        (with-output-to-file (in-here "out/" name ".expanded.ss")
          (lambda () (parameterize ([print-gensym #f])
                       (pretty-print (with-knobs (lambda () (expand/optimize expr env))))))
          'replace))
      (let*-values ([(proc compile-s _a _g)
                     (measure (lambda () (with-knobs (lambda () (compile expr env)))))]
                    [(out first-s _b _h) (measure (lambda () (proc db)))])
        (let loop ([i 0] [best +inf.0] [alloc 0] [gc 0.0])
          (if (< i iters)
              (let-values ([(_ s bytes g) (measure (lambda () (proc db)))])
                (loop (+ i 1) (min best s) bytes g))
              (let* ([want (format "~a/rust/dyn/queries/tpch/~a.out" root (base-name name))]
                     [ok (and (file-exists? want) (string=? (trim (read-file want)) (trim out)))])
                (printf "~5a ~4a ~8,4fs ~8,4fs ~8,4fs ~8,1fMB ~7,4fs\n"
                        name (if ok "ok" "DIFF") compile-s first-s best (/ alloc 1e6) gc)
                (unless ok (printf "~a\n" out))))))))
  names)
