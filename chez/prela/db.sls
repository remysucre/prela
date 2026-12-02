#!chezscheme
;;; The database: tables of columns read from the binary cache
;;; (rust/src/format.rs), as rust/dyn/src/db.rs does.
;;;
;;; Each `<File>_<column>.bin` file has a 32-byte header — magic
;;; "prela2\0\0", u32 kind (0 i64, 1 f64, 2 str), u32 reserved, u64 n,
;;; u64 m — then the payload. Columns are discovered by listing the
;;; directory and loaded into ordinary Scheme vectors:
;;;
;;;   i64 → fxvector (fixnums are 61 bits; every TPC-H value fits, and a
;;;         foreign key's u64::MAX hole reads as -1)
;;;   f64 → flvector
;;;   str → vector of Scheme strings (allocated once, here)
;;;
;;; The file is mmapped and read with `foreign-ref`, compiled unsafe (#3%)
;;; so the copy loop is not dominated by checks.

(library (prela db)
  (export open-db db-column db-table-size db-table-live db-load-seconds)
  (import (chezscheme) (prela runtime))

  (define libc (load-shared-object "libc.dylib"))
  (define c-open (foreign-procedure "open" (string int) int))
  (define c-close (foreign-procedure "close" (int) int))
  (define c-lseek (foreign-procedure "lseek" (int long int) long))
  (define c-mmap (foreign-procedure "mmap" (uptr size_t int int int long) uptr))
  (define c-munmap (foreign-procedure "munmap" (uptr size_t) int))

  ;; Calls (f address length) with the file mapped read-only.
  (define (with-mmap path f)
    (let ([fd (c-open path 0)])
      (when (< fd 0) (errorf 'open-db "cannot open ~a" path))
      (let* ([len (c-lseek fd 0 2)]           ; SEEK_END
             [p (c-mmap 0 len 1 2 fd 0)])     ; PROT_READ, MAP_PRIVATE
        (c-close fd)
        (let ([r (f p len)]) (c-munmap p len) r))))

  (define MAGIC (map char->integer (string->list "prela2\x0;\x0;")))

  ;; The column's data, or #f if the file is not a cache file (Part_type.bin
  ;; is a stale leftover).
  (define (load-column path)
    (with-mmap path
      (lambda (p len)
        (and (>= len 32)
             (equal? MAGIC (map (lambda (i) (foreign-ref 'unsigned-8 p i)) (iota 8)))
             (let ([kind (foreign-ref 'unsigned-32 p 8)]
                   [n (foreign-ref 'unsigned-64 p 16)]
                   [base (+ p 32)])
               (case kind
                 [(0) (let ([v (make-fxvector n)])
                        (do ([i 0 (#3%fx+ i 1)]) ((#3%fx= i n) v)
                          (#3%fxvector-set! v i (#3%foreign-ref 'integer-64 base (#3%fxsll i 3)))))]
                 [(1) (let ([v (make-flvector n)])
                        (do ([i 0 (#3%fx+ i 1)]) ((#3%fx= i n) v)
                          (#3%flvector-set! v i (#3%foreign-ref 'double base (#3%fxsll i 3)))))]
                 [(2) (let ([v (make-vector n)] [bytes (+ base (* 4 (+ n 1)))])
                        (do ([i 0 (fx+ i 1)]) ((fx= i n) v)
                          (let* ([s (foreign-ref 'unsigned-32 base (fx* 4 i))]
                                 [e (foreign-ref 'unsigned-32 base (fx* 4 (fx+ i 1)))]
                                 [bv (make-bytevector (fx- e s))])
                            (do ([j 0 (fx+ j 1)]) ((fx= j (fx- e s)))
                              (bytevector-u8-set! bv j (foreign-ref 'unsigned-8 bytes (fx+ s j))))
                            (vector-set! v i (utf8->string bv)))))]
                 [else (errorf 'open-db "~a: unsupported kind ~a" path kind)]))))))

  ;; columns: "table.column" → data; sizes: table → row count; live:
  ;; table → its holes column (an fxvector, row live iff ≥ 0) or #f.
  (define-record-type db (fields columns sizes live load-seconds))

  ;; `schema`: ((table (file "File") [(holes . column)]) ...). Loads every
  ;; column of every table, eagerly.
  (define (open-db dir schema)
    (let ([t0 (now)]
          [columns (make-hashtable string-hash string=?)]
          [sizes (make-eq-hashtable)]
          [live (make-eq-hashtable)]
          [files (directory-list dir)])
      (for-each
        (lambda (spec)
          (let* ([table (car spec)]
                 [prefix (string-append (cadr (assq 'file (cdr spec))) "_")]
                 [lp (string-length prefix)])
            (for-each
              (lambda (f)
                (let ([lf (string-length f)])
                  (when (and (> lf (+ lp 4)) (string=? (substring f 0 lp) prefix)
                             (string=? (substring f (- lf 4) lf) ".bin"))
                    (let ([data (load-column (string-append dir "/" f))]
                          [name (format "~a.~a" table (substring f lp (- lf 4)))])
                      (if data
                          (begin
                            (hashtable-set! columns name data)
                            (hashtable-set! sizes table
                              (cond [(fxvector? data) (fxvector-length data)]
                                    [(flvector? data) (flvector-length data)]
                                    [else (vector-length data)])))
                          (fprintf (current-error-port)
                                   "warning: skipping ~a: not a prela cache file\n" f))))))
              files)
            (hashtable-set! live table
              (cond [(assq 'holes (cdr spec))
                     => (lambda (h) (hashtable-ref columns (format "~a.~a" table (cdr h)) #f))]
                    [else #f]))))
        schema)
      (make-db columns sizes live (- (now) t0))))

  (define (db-column db table name)
    (or (hashtable-ref (db-columns db) (format "~a.~a" table name) #f)
        (errorf 'db "no column ~a.~a" table name)))

  (define (db-table-size db table) (hashtable-ref (db-sizes db) table #f))
  (define (db-table-live db table) (hashtable-ref (db-live db) table #f))
  )
