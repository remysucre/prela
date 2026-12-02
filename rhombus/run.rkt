#lang racket/base
;; racket run.rkt [-n iters] q1 q6 q9 ...
;; Runs each queries/<q>.rhm's `run` (build the query in Rhombus, stage,
;; compile, execute, format) and checks it against rust/dyn's expected
;; output. The first run loads the columns the query needs; that time is
;; reported as "load" and left out of the rest.

(require racket/runtime-path racket/string racket/list racket/file racket/cmdline
         "prela/stage.rkt" "prela/store.rkt")

(define-runtime-path here ".")
(define iters 5)
(define names
  (command-line #:once-each [("-n") n "timed runs after the first" (set! iters (string->number n))]
                #:args names names))

(define (now) (current-inexact-milliseconds))
(define (secs ms) (/ ms 1000.0))

(define (~a5 s) (string-append s (make-string (max 0 (- 5 (string-length s))) #\space)))
(define (~a9 s) (string-append (make-string (max 0 (- 9 (string-length s))) #\space) s))
(define (fmt x) (~a9 (real->decimal-string x 4)))

(printf "~a ~a ~a ~a ~a ~a ~a\n" (~a5 "query") (~a5 "ok") (~a9 "load") (~a9 "codegen") (~a9 "compile")
        (~a9 "run") (~a9 "total"))

(for ([name names])
  (define run (dynamic-require (build-path here "queries" (string-append name ".rhm")) 'run))
  (define load0 (store-load-seconds (current-store)))
  (define out (run))
  (define load (- (store-load-seconds (current-store)) load0))
  ;; Best of `iters`, per phase.
  (define-values (codegen compile exec total)
    (for/fold ([cg +inf.0] [cc +inf.0] [ex +inf.0] [tt +inf.0]) ([_ iters])
      (collect-garbage 'minor)
      (define t0 (now))
      (run)
      (define t (secs (- (now) t0)))
      (define phases (last-timings))
      (values (min cg (first phases)) (min cc (second phases)) (min ex (third phases)) (min tt t))))
  (define want (string-trim (file->string (build-path here 'up "rust" "dyn" "queries" "tpch"
                                                      (string-append name ".out")))))
  (define ok (string=? want (string-trim out)))
  (printf "~a ~a ~a ~a ~a ~a ~a\n" (~a5 name) (~a5 (if ok "ok" "DIFF")) (fmt load) (fmt codegen)
          (fmt compile) (fmt exec) (fmt total))
  (unless ok (displayln out)))
