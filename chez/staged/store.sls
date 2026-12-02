#!chezscheme
;;; Columns for staged queries, loaded lazily from the binary cache
;;; (rust/src/format.rs) and kept in the representations generated code
;;; wants to index directly:
;;;
;;;   i64 → fxvector (a foreign key's u64::MAX hole reads as -1)
;;;   f64 → flvector
;;;   str → raw bytes: an fxvector of n+1 offsets and one bytevector, so no
;;;         Scheme string is made per row
;;;   str, dictionary-encoded on request → an fxvector of codes and a vector
;;;         of the distinct strings, codes in first-seen order
;;;
;;; Every column is loaded once and cached; `store-load-seconds` is the
;;; total time spent loading and encoding, so a harness can separate it
;;; from query time.

(library (staged store)
  (export open-store store-load-seconds fx-col fl-col str-col dict-col
          str-col-offs str-col-bytes dict-codes dict-strings
          bytes-contains? now)
  (import (chezscheme))

  (define libc (load-shared-object "libc.dylib"))
  (define c-open (foreign-procedure "open" (string int) int))
  (define c-close (foreign-procedure "close" (int) int))
  (define c-lseek (foreign-procedure "lseek" (int long int) long))
  (define c-mmap (foreign-procedure "mmap" (uptr size_t int int int long) uptr))
  (define c-munmap (foreign-procedure "munmap" (uptr size_t) int))
  (define c-memcpy (foreign-procedure "memcpy" (u8* uptr size_t) void))

  (define (now)
    (let ([t (current-time 'time-monotonic)])
      (+ (time-second t) (/ (time-nanosecond t) 1e9))))

  (define-record-type store (fields dir cache (mutable load-seconds)))
  (define-record-type (str-data make-str-data str-data?)
    (fields (immutable offs str-col-offs) (immutable bytes str-col-bytes)))
  (define-record-type dict (fields codes strings))

  (define (open-store dir) (make-store dir (make-hashtable string-hash string=?) 0.0))

  ;; The cached value for `key`, made by `(make)` and timed on first use.
  ;; Only the outermost make is timed, since makes nest (a dictionary
  ;; encoding loads its string column).
  (define timing? #f)
  (define (cached st key make)
    (or (hashtable-ref (store-cache st) key #f)
        (let ([v (if timing?
                     (make)
                     (let ([t0 (now)])
                       (set! timing? #t)
                       (let ([v (make)])
                         (set! timing? #f)
                         (store-load-seconds-set! st (+ (store-load-seconds st) (- (now) t0)))
                         v)))])
          (hashtable-set! (store-cache st) key v)
          v)))

  ;; Calls (f payload n m kind) on the mapped file, after the header check.
  (define (with-column st file col f)
    (let* ([path (format "~a/~a_~a.bin" (store-dir st) file col)]
           [fd (c-open path 0)])
      (when (< fd 0) (errorf 'store "cannot open ~a" path))
      (let* ([len (c-lseek fd 0 2)]
             [p (c-mmap 0 len 1 2 fd 0)])
        (c-close fd)
        (unless (and (>= len 32)
                     (= (foreign-ref 'unsigned-64 p 0)
                        (bytevector-u64-ref (string->utf8 "prela2\x0;\x0;") 0 'little)))
          (errorf 'store "~a: not a prela cache file" path))
        (let ([r (f (+ p 32) (foreign-ref 'unsigned-64 p 16)
                    (foreign-ref 'unsigned-64 p 24) (foreign-ref 'unsigned-32 p 8))])
          (c-munmap p len)
          r))))

  (define (expect kind want path)
    (unless (= kind want) (errorf 'store "~a: kind ~a, expected ~a" path kind want)))

  (define (fx-col st file col)
    (cached st (format "fx:~a_~a" file col)
      (lambda ()
        (with-column st file col
          (lambda (p n m kind)
            (expect kind 0 col)
            (let ([v (make-fxvector n)])
              (do ([i 0 (#3%fx+ i 1)]) ((#3%fx= i n) v)
                (#3%fxvector-set! v i (#3%foreign-ref 'integer-64 p (#3%fxsll i 3))))))))))

  (define (fl-col st file col)
    (cached st (format "fl:~a_~a" file col)
      (lambda ()
        (with-column st file col
          (lambda (p n m kind)
            (expect kind 1 col)
            (let ([v (make-flvector n)])
              (do ([i 0 (#3%fx+ i 1)]) ((#3%fx= i n) v)
                (#3%flvector-set! v i (#3%foreign-ref 'double p (#3%fxsll i 3))))))))))

  (define (str-col st file col)
    (cached st (format "str:~a_~a" file col)
      (lambda ()
        (with-column st file col
          (lambda (p n m kind)
            (expect kind 2 col)
            (let ([offs (make-fxvector (+ n 1))] [bytes (make-bytevector m)])
              (do ([i 0 (#3%fx+ i 1)]) ((#3%fx> i n))
                (#3%fxvector-set! offs i (#3%foreign-ref 'unsigned-32 p (#3%fxsll i 2))))
              (c-memcpy bytes (+ p (* 4 (+ n 1))) m)
              (make-str-data offs bytes)))))))

  ;; Dictionary-encodes a string column. Strings of up to 7 bytes are keyed
  ;; by their bytes packed into a fixnum, so short low-cardinality columns
  ;; (flags, statuses, names) are encoded without allocating per row.
  (define (dict-col st file col)
    (cached st (format "dict:~a_~a" file col)
      (lambda ()
        (let* ([s (str-col st file col)]
               [offs (str-col-offs s)] [bytes (str-col-bytes s)]
               [n (fx- (fxvector-length offs) 1)]
               [codes (make-fxvector n)]
               [short (make-eqv-hashtable)]
               [long (make-hashtable string-hash string=?)]
               [strings '()] [count 0])
          (define (code-of table key string-thunk)
            (or (hashtable-ref table key #f)
                (let ([c count])
                  (hashtable-set! table key c)
                  (set! strings (cons (string-thunk) strings))
                  (set! count (fx+ count 1))
                  c)))
          (do ([i 0 (fx+ i 1)]) ((fx= i n))
            (let* ([a (fxvector-ref offs i)] [b (fxvector-ref offs (fx+ i 1))] [len (fx- b a)]
                   [substr (lambda () (let ([bv (make-bytevector len)])
                                        (bytevector-copy! bytes a bv 0 len)
                                        (utf8->string bv)))])
              (fxvector-set! codes i
                (if (fx<= len 7)
                    (code-of short
                             (let loop ([j a] [k len])
                               (if (fx= j b) k (loop (fx+ j 1) (fx+ (fxsll k 8) (bytevector-u8-ref bytes j)))))
                             substr)
                    (code-of long (substr) substr)))))
          (make-dict codes (list->vector (reverse strings)))))))

  ;; Whether string i of `s` contains the bytes of `pat`.
  (define (bytes-contains? s i pat)
    (let* ([offs (str-col-offs s)] [bytes (str-col-bytes s)]
           [a (fxvector-ref offs i)] [b (fxvector-ref offs (fx+ i 1))]
           [m (bytevector-length pat)])
      (let loop ([i a])
        (and (fx<= (fx+ i m) b)
             (or (let match ([j 0])
                   (or (fx= j m)
                       (and (fx= (bytevector-u8-ref bytes (fx+ i j)) (bytevector-u8-ref pat j))
                            (match (fx+ j 1)))))
                 (loop (fx+ i 1)))))))
  )
