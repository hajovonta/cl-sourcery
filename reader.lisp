(in-package #:cl-sourcery)

;;; --- Source-preserving reader ---
;;;
;;; A custom readtable that captures the raw text of list forms
;;; before the standard reader processes them. This preserves
;;; whitespace, comments, and formatting.

(defvar *last-source-text* nil
  "The raw text of the most recently read list form. Fallback for simple cases.")

(defvar *source-text-map*
  #+sbcl (make-hash-table :test 'eq :weakness :key)
  #-sbcl (make-hash-table :test 'eq)
  "Weak hash table mapping form cons cells (by EQ identity) to their source text.
Keyed by the exact cons cell returned from read, so at expansion time we can
retrieve the text for the specific form being expanded.")

(defun get-source-text-for (form)
  "Retrieve the source text associated with FORM. Falls back to
*LAST-SOURCE-TEXT* only when that text plausibly is FORM's source (see
TEXT-MATCHES-FORM-P): the fallback covers forms that are equal to, but not the
same cons as, what the reader returned. Without the check, a definition whose
text was never captured (e.g. read while the capturing readtable was not
installed) would be registered with the text of an unrelated form."
  (or (gethash form *source-text-map*)
      (let ((text *last-source-text*))
        (when (and text (text-matches-form-p text form))
          text))))

(defun text-head-tokens (text)
  "The first two tokens of the list form in TEXT, as strings: the head (e.g.
\"defun\") and the name. A name written as a list, like (setf foo) or
(my-struct (:constructor ...)), yields the first token inside it. Returns
NIL if TEXT does not start with an open paren."
  (let ((len (length text))
        (pos 0))
    (labels ((skip-space ()
               (loop while (and (< pos len)
                                (member (char text pos) '(#\Space #\Tab #\Newline #\Return #\Page)))
                     do (incf pos)))
             (token ()
               (skip-space)
               (when (and (< pos len) (char= (char text pos) #\())
                 (incf pos)
                 (skip-space))
               (let ((start pos))
                 (loop while (and (< pos len)
                                  (not (member (char text pos)
                                               '(#\Space #\Tab #\Newline #\Return #\Page #\( #\)))))
                       do (incf pos))
                 (subseq text start pos))))
      (skip-space)
      (when (and (< pos len) (char= (char text pos) #\())
        (incf pos)
        (let* ((head (token))
               (name (token)))
          (list head name))))))

(defun token-designates-p (token name)
  "True if TOKEN, as written in source, names NAME (a symbol or string).
Ignores a package prefix, surrounding |bars| or \"quotes\", and case."
  (let* ((colon (position #\: token :from-end t))
         (bare (string-trim "|\"" (if colon (subseq token (1+ colon)) token))))
    (and (plusp (length bare))
         (string-equal bare (if (symbolp name) (symbol-name name) name)))))

(defun text-matches-form-p (text form)
  "True if TEXT looks like the source of FORM: same head operator and same
definition name. Conservative: any doubt returns NIL."
  (when (and (consp form) (symbolp (car form)) (consp (cdr form)))
    (let* ((name (cadr form))
           (name (if (and (consp name) (symbolp (car name))) (car name) name))
           (tokens (text-head-tokens text)))
      (and tokens
           (or (symbolp name) (stringp name))
           (token-designates-p (first tokens) (car form))
           (token-designates-p (second tokens) name)))))

(defvar *sourcery-readtable* (copy-readtable nil)
  "Readtable with source-capturing ( reader macro.")

(defun read-balanced-form (stream)
  "Read characters from STREAM starting after the opening paren,
   tracking balanced parens, strings, comments, and escapes.
   Returns the full text including the opening paren."
  (let ((result (make-array 64 :element-type 'character
                               :adjustable t :fill-pointer 0))
        (depth 1))
    (vector-push-extend #\( result)
    (loop
      (let ((ch (read-char stream nil nil)))
        (unless ch
          (return (coerce result 'simple-string)))
        (vector-push-extend ch result)
        (cond
          ;; String literal — read until unescaped closing quote
          ((char= ch #\")
           (loop
             (let ((c (read-char stream nil nil)))
               (unless c (return-from read-balanced-form
                           (coerce result 'simple-string)))
               (vector-push-extend c result)
               (cond
                 ((char= c #\\)
                  (let ((next (read-char stream nil nil)))
                    (when next (vector-push-extend next result))))
                 ((char= c #\")
                  (return))))))
          ;; Line comment — read until newline
          ((char= ch #\;)
           (loop
             (let ((c (read-char stream nil nil)))
               (unless c (return-from read-balanced-form
                           (coerce result 'simple-string)))
               (vector-push-extend c result)
               (when (char= c #\Newline) (return)))))
          ;; # dispatch — handle reader macros that affect paren/quote tracking
          ((char= ch #\#)
           (let ((next (peek-char nil stream nil nil)))
             (cond
               ;; #\ character literal — consume the character name
               ((and next (char= next #\\))
                (vector-push-extend (read-char stream) result) ; consume backslash
                (let ((c (read-char stream nil nil)))
                  (when c
                    (vector-push-extend c result)
                    ;; If alphabetic, might be a named char like #\Newline
                    (when (alpha-char-p c)
                      (loop for nc = (peek-char nil stream nil nil)
                            while (and nc (alphanumericp nc))
                            do (vector-push-extend (read-char stream) result))))))
               ;; #| block comment — nested, consume until matching |#
               ((and next (char= next #\|))
                (vector-push-extend (read-char stream) result)
                (let ((nesting 1))
                  (loop
                    (let ((c (read-char stream nil nil)))
                      (unless c (return-from read-balanced-form
                                  (coerce result 'simple-string)))
                      (vector-push-extend c result)
                      (cond
                        ((and (char= c #\|)
                              (let ((nc (peek-char nil stream nil nil)))
                                (when (and nc (char= nc #\#))
                                  (vector-push-extend (read-char stream) result)
                                  t)))
                         (decf nesting)
                         (when (zerop nesting) (return)))
                        ((and (char= c #\#)
                              (let ((nc (peek-char nil stream nil nil)))
                                (when (and nc (char= nc #\|))
                                  (vector-push-extend (read-char stream) result)
                                  t)))
                         (incf nesting)))))))
               ;; #( vector literal — opens a paren
               ((and next (char= next #\())
                (vector-push-extend (read-char stream) result)
                (incf depth))
               ;; #" — namestring syntax in some implementations, treat " as string
               ((and next (char= next #\"))
                ;; Don't consume — let the main loop handle " on next iteration
                nil)
               ;; All other # dispatches (#., #', #+, #-, #:, #x, #o, #b, #S, #A, #P, #n=, #n#)
               ;; don't affect paren depth or quote state — just continue
               (t nil))))
          ;; Escaped symbol |...|
          ((char= ch #\|)
           (loop
             (let ((c (read-char stream nil nil)))
               (unless c (return-from read-balanced-form
                           (coerce result 'simple-string)))
               (vector-push-extend c result)
               (when (char= c #\|) (return)))))
          ;; Open paren — increase depth
          ((char= ch #\()
           (incf depth))
          ;; Close paren — decrease depth
          ((char= ch #\))
           (decf depth)
           (when (zerop depth)
             ;; Capture trailing comment on same line (e.g. ") ; comment")
             (loop for c = (peek-char nil stream nil nil)
                   while (and c (member c '(#\Space #\Tab)))
                   do (vector-push-extend (read-char stream) result))
             (when (and (peek-char nil stream nil nil)
                        (char= (peek-char nil stream nil nil) #\;))
               (loop for c = (read-char stream nil nil)
                     while (and c (not (char= c #\Newline)))
                     do (vector-push-extend c result)))
             (return (coerce result 'simple-string)))))))))

(defun sourcery-paren-reader (stream char)
  "Reader macro for ( that captures raw text then delegates to standard reader."
  (declare (ignore char))
  (let ((text (read-balanced-form stream)))
    (setf *last-source-text* text)
    ;; Now parse the captured text with the standard readtable
    (let ((*readtable* (copy-readtable nil)))
      (let ((form (read-from-string text)))
        ;; Associate this specific cons cell with its source text
        (when (consp form)
          (setf (gethash form *source-text-map*) text))
        form))))

;; Install on our custom readtable
(set-macro-character #\( #'sourcery-paren-reader nil *sourcery-readtable*)
