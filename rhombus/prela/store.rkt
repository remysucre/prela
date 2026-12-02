#lang racket/base
;; Columns, loaded lazily from the binary cache (rust/src/format.rs) into the
;; representations generated code indexes directly. Racket CS's fxvectors,
;; flvectors, bytes and vectors are Chez's own, so they pass straight into
;; code compiled with `vm-eval`.
;;
;;   i64 → fxvector, plus its min and max (key packing needs ranges); a
;;         foreign key's u64::MAX hole reads as -1
;;   f64 → flvector
;;   str → dictionary-encoded: an fxvector of codes (first-seen order) and a
;;         vector of the distinct strings
;;
;; Every column is loaded once; `store-load-seconds` is the total time spent
;; loading, so it can be reported apart from query time.

(require racket/file ffi/unsafe/vm)
(provide open-store store-load-seconds
         store-int-column store-float-column store-str-column store-table-size)

;; Conversion loops, compiled by Chez at optimize-level 3: the copies run
;; once per column, over millions of elements.
(define-values (bytes->fxvector bytes->flvector encode-strings)
  (vm-eval
   '(parameterize ([optimize-level 3])
      (compile
       '(values
         ;; → (values fxvector min max)
         (lambda (bv n)
           (let ([v (make-fxvector n)])
             (let loop ([i 0] [lo (most-positive-fixnum)] [hi (most-negative-fixnum)])
               (if (fx= i n)
                   (values v lo hi)
                   (let ([x (bytevector-s64-native-ref bv (fx+ 32 (fxsll i 3)))])
                     (fxvector-set! v i x)
                     (loop (fx+ i 1) (fxmin lo x) (fxmax hi x)))))))
         (lambda (bv n)
           (let ([v (make-flvector n)])
             (do ([i 0 (fx+ i 1)]) ((fx= i n) v)
               (flvector-set! v i (bytevector-ieee-double-native-ref bv (fx+ 32 (fxsll i 3)))))))
         ;; Dictionary encoding. Strings of up to 7 bytes are keyed by their
         ;; bytes packed into a fixnum, so short low-cardinality columns are
         ;; encoded without allocating per row. → (values codes strings)
         (lambda (bv n)
           (let* ([bytes (fx+ 32 (fx* 4 (fx+ n 1)))]
                  [off (lambda (i) (fx+ bytes (bytevector-u32-native-ref bv (fx+ 32 (fx* 4 i)))))]
                  [codes (make-fxvector n)]
                  [short (make-eqv-hashtable)]
                  [long (make-hashtable string-hash string=?)]
                  [strings '()] [count 0])
             (define (code-of table key make-string)
               (or (hashtable-ref table key #f)
                   (let ([c count])
                     (hashtable-set! table key c)
                     (set! strings (cons (make-string) strings))
                     (set! count (fx+ count 1))
                     c)))
             (do ([i 0 (fx+ i 1)]) ((fx= i n))
               (let* ([a (off i)] [b (off (fx+ i 1))] [len (fx- b a)]
                      [substring (lambda ()
                                   (let ([s (make-bytevector len)])
                                     (bytevector-copy! bv a s 0 len)
                                     (utf8->string s)))])
                 (fxvector-set! codes i
                   (if (fx<= len 7)
                       (code-of short
                                (let loop ([j a] [k len])
                                  (if (fx= j b) k
                                      (loop (fx+ j 1) (fx+ (fxsll k 8) (bytevector-u8-ref bv j)))))
                                substring)
                       (code-of long (substring) substring)))))
             (values codes (list->vector (reverse strings))))))))))

(struct store (dir cache [load-seconds #:mutable]))

(define (open-store dir) (store dir (make-hash) 0.0))

;; The cached value for `key`, made by `(make)` and timed on first use.
(define (cached st key make)
  (hash-ref (store-cache st) key
            (lambda ()
              (define t0 (current-inexact-milliseconds))
              (define v (call-with-values make list))
              (set-store-load-seconds! st (+ (store-load-seconds st)
                                             (/ (- (current-inexact-milliseconds) t0) 1000.0)))
              (hash-set! (store-cache st) key v)
              v)))

(define MAGIC #"prela2\0\0")

;; The file's bytes, its kind and n, after the header check.
(define (read-column st file col)
  (define path (build-path (store-dir st) (format "~a_~a.bin" file col)))
  (define bv (file->bytes path))
  (unless (and (>= (bytes-length bv) 32) (equal? (subbytes bv 0 8) MAGIC))
    (error 'store "~a: not a prela cache file" path))
  (values bv (integer-bytes->integer bv #f #f 8 12) (integer-bytes->integer bv #f #f 16 24)))

(define (expect-kind kind want file col)
  (unless (= kind want)
    (error 'store "~a_~a: cache kind ~a, expected ~a" file col kind want)))

;; → (list fxvector min max)
(define (store-int-column st file col)
  (cached st (list 'int file col)
          (lambda ()
            (define-values (bv kind n) (read-column st file col))
            (expect-kind kind 0 file col)
            (bytes->fxvector bv n))))

(define (store-float-column st file col)
  (car (cached st (list 'float file col)
               (lambda ()
                 (define-values (bv kind n) (read-column st file col))
                 (expect-kind kind 1 file col)
                 (bytes->flvector bv n)))))

;; → (list codes strings)
(define (store-str-column st file col)
  (cached st (list 'str file col)
          (lambda ()
            (define-values (bv kind n) (read-column st file col))
            (expect-kind kind 2 file col)
            (encode-strings bv n))))

;; A table's row count: the n in the header of `col`, one of its columns.
(define (store-table-size st file col)
  (car (cached st (list 'size file)
               (lambda ()
                 (call-with-input-file (build-path (store-dir st) (format "~a_~a.bin" file col))
                   (lambda (in)
                     (define h (read-bytes 32 in))
                     (integer-bytes->integer h #f #f 16 24)))))))
