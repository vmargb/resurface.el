;;; resurface.el --- Resurface material for rereading and review  -*- lexical-binding: t; -*-
;; Author: vmargb
;; Version: 0.4.0
;; Package-Requires: ((emacs "27.1"))
;; Keywords: notes, spaced-repetition, org, feynman
;; URL: https://github.com/vmargb/resurface.el

;;; Commentary:
;;
;; resurface.el brings long-form notes back for rereading.  It is not a
;; flashcard trainer: there is no mastery, no graduation, no debt pile.
;;
;; Every item sits on a priority SHELF with a cadence (`resurface-shelves').
;; An item is eligible once a full cadence has passed since you last read
;; it.  Eligible items are ranked by staleness (time since read divided by
;; cadence) and a session serves a small batch of the stalest.  Time off
;; never resets anything.
;;
;; FILES ARE NEVER MODIFIED, all scheduling metadata lives externally in
;; the JSON index file `resurface-index-file'.
;;
;; Quick start:
;;   M-x resurface-leitner                  Open the group dashboard
;;   M-x resurface-leitner-add-group        Add a new group
;;   M-x resurface-leitner-add-file         Add current buffer's file to a group
;;   M-x resurface-add-org-headings         Track an Org file heading by heading
;;   M-x resurface-add-heading-at-point     Track one heading
;;   M-x resurface-healthcheck              Sync moved, deleted and new headings
;;   M-x resurface-leitner-start-session    Reread a batch (C-u: one group)
;;   M-x resurface-leitner-review-parked    Browse parked items (C-u: one group)
;;
;; Every mode has a `?' binding for its keymap.
;;
;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'json)
(require 'tabulated-list)

(declare-function dired-get-marked-files "dired")
(declare-function org-back-to-heading "org")
(declare-function org-entry-get "org")
(declare-function org-get-heading "org")
(declare-function org-link-display-format "ol")
(declare-function org-narrow-to-subtree "org")
(declare-function org-fold-show-context "org-fold")
(declare-function org-fold-show-subtree "org-fold")
(declare-function org-show-context "org")
(declare-function org-show-subtree "org")
(declare-function outline-next-heading "outline")
(declare-function evil-set-initial-state "evil-core")
(declare-function evil-make-overriding-map "evil-core")
(declare-function evil-normalize-keymaps "evil-core")
(declare-function evil-next-line "evil-commands")
(declare-function evil-previous-line "evil-commands")


;; ===========================================================================
;;  Customisation

(defgroup resurface nil
  "Spaced rereading for long-form notes."
  :group 'applications
  :prefix "leitner-")

(defcustom resurface-index-file
  (expand-file-name "var/resurface.json" user-emacs-directory)
  "Path to the JSON file storing all review metadata.
Note files are never touched, so all state lives here."
  :type 'file
  :group 'resurface)

(defcustom resurface-shelves
  '(("pin" . 7) ("warm" . 30) ("cool" . 90) ("deep" . 240))
  "Priority shelves as (NAME . DAYS), ordered tightest to loosest.
DAYS is the minimum gap before an item on the shelf is offered again."
  :type '(alist :key-type string :value-type integer)
  :group 'resurface)

(defcustom resurface-default-shelf "warm"
  "Shelf given to newly added items."
  :type 'string
  :group 'resurface)

(defcustom resurface-never-seen-staleness 3.0
  "Staleness score given to items that have never been read.
A read item scores 1.0 when it first becomes eligible and 3.0 once
three cadences have passed.  Raise this to see new material sooner."
  :type 'number
  :group 'resurface)

(defcustom resurface-staleness-jitter 0.1
  "Maximum random amount added to a staleness score when queueing.
Keeps the order from calcifying.  0 disables it."
  :type 'number
  :group 'resurface)

(defcustom resurface-skip-days 3
  "Days a skipped item stays out of the queue."
  :type 'integer
  :group 'resurface)

(defcustom resurface-narrow-to-heading t
  "Non-nil to narrow to the subtree while reviewing a heading item."
  :type 'boolean
  :group 'resurface)

(defcustom resurface-healthcheck-auto-add nil
  "Non-nil to add new headings of tracked files without asking."
  :type 'boolean
  :group 'resurface)

(defcustom resurface-leitner-feynman-heading "Feynman Attempts"
  "Org heading under which saved Feynman attempts are appended.
Headings under it are never treated as items."
  :type 'string
  :group 'resurface)

(defcustom resurface-leitner-default-group "General"
  "Default group name when none is specified."
  :type 'string
  :group 'resurface)

(defcustom resurface-leitner-session-max-items 8
  "Maximum number of items to queue in one review session.
Nil removes the cap and queues every eligible item."
  :type '(choice (const :tag "No limit" nil)
                 (integer :tag "Max items per session"))
  :group 'resurface)

;; enable things like olivetti, writetoom etc...
(defcustom resurface-leitner-before-review-hook nil
  "Hook run right after a note file is revealed in a review session."
  :type 'hook
  :group 'resurface)

(defcustom resurface-leitner-after-session-hook nil
  "Hook run immediately after a review session is fully completed."
  :type 'hook
  :group 'resurface)

;; ===========================================================================
;;  Internal State
;;
;; resurface--data  =  ((:groups . HASH-TABLE)  (:dirty . BOOL))
;;   HASH-TABLE  : group-name (string) -> group-alist
;;   group-alist : ((:name . STRING) (:items . ITEMS) (:feynman . BOOL)
;;                  (:tracked-sources . SOURCES))
;;   source      : ((:path . STRING) (:max-level . INT-OR-NIL)
;;                  (:auto-sync . BOOL) (:ignored . HEADING-IDS))
;;   item-alist  : ((:path . STRING)
;;                  (:kind . file|heading)
;;                  (:heading-id . STRING) (:outline-path . STRINGS)
;;                  (:title . STRING)      ; these three for headings only
;;                  (:shelf . STRING)
;;                  (:last-seen . INT)     ; last completed reread, 0 = never
;;                  (:snooze-until . INT)  ; 0 = not snoozed
;;                  (:parked . BOOL)       ; only ever set by the user
;;                  (:added . INT))

(defvar resurface--data nil
  "In-memory Resurface index (Leitner groups).
Nil until first initialisation.")

;; :queue (group-name . item-alist) pairs left to review, :reviewed count,
;; :total count, :group-filter string-or-nil
(defvar resurface--leitner-session nil
  "Active review session state, or nil when idle.")

(defvar crm-separator)
(defvar resurface-leitner-review-minor-mode)
(defvar-local resurface--narrowed nil
  "Non-nil when review mode narrowed this buffer.")
(defvar-local resurface--leitner-gv-group nil
  "Group name this detail view is showing.")


;; ====================================================================
;;  Small Utilities

(defun resurface--now ()
  "Return the current time as a Unix timestamp (integer)."
  (floor (float-time)))

(defun resurface--get (item key)
  "Return the value of KEY in ITEM."
  (cdr (assq key item)))

(defun resurface--heading-p (item)
  "Non-nil when ITEM is a heading item."
  (eq (resurface--get item :kind) 'heading))

(defun resurface--item-key (item)
  "Primary key of ITEM: (PATH . HEADING-ID), the id nil for files."
  (cons (resurface--get item :path) (resurface--get item :heading-id)))

(defun resurface--item-name (item)
  "Short name of ITEM: heading title or file name."
  (if (resurface--heading-p item)
      (resurface--get item :title)
    (file-name-nondirectory (resurface--get item :path))))

(defun resurface--item-label (item)
  "Name of ITEM for list views, with the file for headings."
  (if (resurface--heading-p item)
      (format "%s  (%s)" (resurface--item-name item)
              (file-name-nondirectory (resurface--get item :path)))
    (resurface--item-name item)))

(defun resurface--shelf-names ()
  "Configured shelf names, tightest first."
  (mapcar #'car resurface-shelves))

(defun resurface--shelf-days (shelf)
  "Cadence in days of SHELF, using the default shelf if SHELF is unknown."
  (or (cdr (assoc shelf resurface-shelves))
      (cdr (assoc resurface-default-shelf resurface-shelves))
      30))

(defun resurface--shelf-move (shelf step)
  "Return the shelf STEP tiers looser than SHELF (negative is tighter)."
  (let* ((names (resurface--shelf-names))
         (pos (or (seq-position names shelf)
                  (seq-position names resurface-default-shelf)
                  0)))
    (nth (max 0 (min (1- (length names)) (+ pos step))) names)))

(defun resurface--format-ts (ts)
  "Format Unix timestamp TS as YYYY-MM-DD, or \"Never\" for 0 or nil."
  (if (or (null ts) (= ts 0)) "Never"
    (format-time-string "%Y-%m-%d" (seconds-to-time ts))))

(defun resurface--shuffle (seq)
  "Return a shuffled copy of SEQ using fisher-yates algorithm."
  (let ((v (vconcat seq)))
    (dotimes (i (length v))
      (let ((j (+ i (random (- (length v) i)))))
        (cl-rotatef (aref v i) (aref v j))))
    (append v nil)))

(defun resurface--age-str (ts)
  "Return a short \"how long ago\" string for Unix timestamp TS."
  (let ((days (/ (- (resurface--now) ts) 86400.0)))
    (if (< days 1) "<1d" (format "%dd" (floor days)))))

;; ===========================================================================
;;  Generic Collection Helpers
;;
;; Leitner groups are, underneath, "a hash-table of id -> alist with an
;; :items list": the traversal and filtering logic over that shape doesn't
;; care which domain it's in, so it's written once here.
;; wrappers supplying their own hash-table and predicates, see
;; `resurface--leitner-due-pairs'.

(defun resurface--collection-all-pairs (table)
  "All (id . item-alist) pairs across every collection in hash-table TABLE.
TABLE maps some id to an alist containing an :items list."
  (let (result)
    (maphash (lambda (id coll)
               (dolist (item (cdr (assq :items coll)))
                 (push (cons id item) result)))
             table)
    result))

(defun resurface--collection-filter-pairs (table pred &optional match-id)
  "Pairs from TABLE whose item satisfies PRED.
When MATCH-ID is non-nil, only pairs whose id is `equal' to it are kept."
  (seq-filter
   (lambda (pair)
     (and (or (null match-id) (equal (car pair) match-id))
          (funcall pred (cdr pair))))
   (resurface--collection-all-pairs table)))

(defun resurface--build-item (item &rest overrides)
  "Copy ITEM with OVERRIDES (a :key value plist) applied."
  (let ((new (copy-alist item)))
    (while overrides
      (let ((key (pop overrides)) (val (pop overrides)))
        (if (assq key new) (setcdr (assq key new) val)
          (push (cons key val) new))))
    new))


;; ===========================================================================
;;  Scheduling: shelves + staleness
;;
;; Nothing stores a due date, so there is no backlog to accumulate.  An
;; item is either eligible or not, and eligible items compete on staleness.

(defun resurface--item-eligible-p (item &optional now)
  "Non-nil when ITEM may be offered at time NOW."
  (let ((now (or now (resurface--now)))
        (seen (resurface--get item :last-seen)))
    (and (not (resurface--get item :parked))
         (>= now (resurface--get item :snooze-until))
         (or (= seen 0)
             (>= (- now seen)
                 (* (resurface--shelf-days (resurface--get item :shelf))
                    86400))))))

(defun resurface--item-staleness (item &optional now)
  "Cadences elapsed since ITEM was last read, or the never-seen score."
  (let ((seen (resurface--get item :last-seen)))
    (if (= seen 0)
        (float resurface-never-seen-staleness)
      (/ (- (or now (resurface--now)) seen)
         (* 86400.0 (resurface--shelf-days (resurface--get item :shelf)))))))

(defun resurface--item-days-until-eligible (item)
  "Whole and fractional days until unparked ITEM becomes eligible."
  (let* ((seen (resurface--get item :last-seen))
         (ready (max (resurface--get item :snooze-until)
                     (if (= seen 0) 0
                       (+ seen (* 86400 (resurface--shelf-days
                                         (resurface--get item :shelf))))))))
    (max 0.0 (/ (- ready (resurface--now)) 86400.0))))

(defun resurface--item-snoozed-p (item)
  "Non-nil when ITEM is currently snoozed."
  (> (resurface--get item :snooze-until) (resurface--now)))

(defun resurface--rank-pairs (pairs)
  "Return PAIRS sorted stalest first, with a little random jitter."
  (let* ((now (resurface--now))
         (scored
          (mapcar (lambda (pair)
                    (cons (+ (resurface--item-staleness (cdr pair) now)
                             (* resurface-staleness-jitter
                                (/ (random 1000) 1000.0)))
                          pair))
                  pairs)))
    (mapcar #'cdr (sort scored (lambda (a b) (> (car a) (car b)))))))


;; ===========================================================================
;;  Item Lifecycle

(defun resurface--leitner-make-item (path)
  "Return a fresh, never-seen item-alist for PATH."
  (list (cons :path         (expand-file-name path))
        (cons :kind         'file)
        (cons :heading-id   nil)
        (cons :outline-path nil)
        (cons :title        nil)
        (cons :shelf        resurface-default-shelf)
        (cons :last-seen    0)
        (cons :snooze-until 0)
        (cons :parked       nil)
        (cons :added        (resurface--now))))

(defun resurface--leitner-item-parked-p (item)
  "Non-nil when ITEM is parked."
  (resurface--get item :parked))

(defun resurface--leitner-item-rate (item outcome)
  "Return a NEW item-alist for ITEM rated with OUTCOME.
OUTCOME is `reread' (or `familiar'), `revised', `bump-up' (tighter
shelf), `bump-down' (looser shelf), `partial', `skip', `park',
`unpark' or `reset'."
  (let ((now (resurface--now)))
    (pcase outcome
      ((or 'reread 'familiar 'revised)
       (resurface--build-item item :last-seen now :snooze-until 0))
      ((or 'bump-up 'bump-down)
       (resurface--build-item
        item
        :shelf (resurface--shelf-move (resurface--get item :shelf)
                                      (if (eq outcome 'bump-up) -1 1))
        :last-seen now :snooze-until 0))
      ('partial (resurface--build-item item :snooze-until (+ now 86400)))
      ('skip (resurface--build-item
              item :snooze-until (+ now (* resurface-skip-days 86400))))
      ('park (resurface--build-item item :parked t))
      ('unpark (resurface--build-item item :parked nil))
      ('reset (resurface--build-item
               item :last-seen 0 :snooze-until 0 :parked nil))
      (_ (error "Resurface: unknown outcome %S" outcome)))))

(defun resurface--leitner-outcome-label (outcome new-item)
  "Human-readable line describing what OUTCOME did to give NEW-ITEM."
  (let ((shelf (resurface--get new-item :shelf)))
    (pcase outcome
      ((or 'reread 'familiar)
       (format "Reread, back in about %d days" (resurface--shelf-days shelf)))
      ('revised (format "Revised, stays on %s" shelf))
      ((or 'bump-up 'bump-down)
       (format "Now on %s (every %d days)" shelf (resurface--shelf-days shelf)))
      ('partial "Paused, offered again tomorrow")
      ('skip (format "Skipped for %d days" resurface-skip-days))
      ('park "Parked"))))


;; ===========================================================================
;;  Org prompt extraction

(defun resurface--leitner-extract-prompt (path)
  "Scan the first 1000 bytes of PATH for a review prompt.
Looks for #+LEITNER_PROMPT: first, then falls back to #+TITLE:."
  (when (file-exists-p path)
    (with-temp-buffer
      (insert-file-contents path nil 0 1000)
      (goto-char (point-min))
      (cond
       ((re-search-forward "^#\\+LEITNER_PROMPT:\\s-*\\(.*\\)$" nil t)
        (match-string-no-properties 1))
       ((re-search-forward "^#\\+TITLE:\\s-*\\(.*\\)$" nil t)
        (match-string-no-properties 1))
       (t nil)))))  ; nil for non-org files

(defun resurface--leitner-insert-prompt-keyword (path prompt)
  "Insert a #+LEITNER_PROMPT: line containing PROMPT into PATH.
Places it after an existing #+TITLE: line (matched case-insensitively,
so Denote's lowercase #+title: is handled too)."
  (cl-flet ((splice ()
              (goto-char (point-min))
              (if (re-search-forward "^#\\+[Tt][Ii][Tt][Ll][Ee]:.*$"
                                      (+ (point-min) 1000) t)
                  (progn (end-of-line)
                         (insert (format "\n#+LEITNER_PROMPT: %s" prompt)))
                (goto-char (point-min))
                (insert (format "#+LEITNER_PROMPT: %s\n" prompt)))))
    (let ((existing-buf (get-file-buffer path)))
      (if existing-buf
          (with-current-buffer existing-buf
            (save-excursion (splice))
            (save-buffer))
        (with-temp-buffer
          (insert-file-contents path)
          (splice)
          (write-region (point-min) (point-max) path nil 'silent))))))


;; ===========================================================================
;;  Groups & Index Accessors

(defun resurface--ensure-data ()
  "Initialise `resurface--data', loading from disk when available."
  (unless resurface--data
    (if (file-exists-p (expand-file-name resurface-index-file))
        (resurface-load)
      (setq resurface--data (resurface--empty-data)))))

(defun resurface--leitner-groups-ht ()
  "Return the groups hash-table."
  (cdr (assq :groups resurface--data)))

(defun resurface--leitner-group-names ()
  "Return a sorted list of all group names."
  (sort (hash-table-keys (resurface--leitner-groups-ht)) #'string<))

(defun resurface--leitner-get-group (name)
  "Return the group alist for NAME, or nil."
  (gethash name (resurface--leitner-groups-ht)))

(defun resurface--leitner-get-or-create-group (name)
  "Return the group alist for NAME, creating it if it does not exist."
  (or (resurface--leitner-get-group name)
      (let ((g (list (cons :name name) (cons :items nil) (cons :feynman nil)
                     (cons :tracked-sources nil))))
        (puthash name g (resurface--leitner-groups-ht))
        g)))

(defun resurface--group-put (group key value)
  "Set KEY to VALUE in GROUP, mutating it in place."
  (if (assq key group)
      (setcdr (assq key group) value)
    (nconc group (list (cons key value)))))

(defun resurface--leitner-group-feynman-p (gname)
  "Non-nil if group GNAME has Feynman mode enabled."
  (and gname (cdr (assq :feynman (resurface--leitner-get-group gname)))))

(defun resurface--leitner-set-group-feynman (gname value)
  "Set GNAME's Feynman-mode flag to VALUE (mutates in-place)."
  (let ((g (resurface--leitner-get-group gname)))
    (when g (resurface--group-put g :feynman value))))

(defun resurface--leitner-group-items (name)
  "Return the items list for group NAME (may be nil)."
  (cdr (assq :items (resurface--leitner-get-group name))))

(defun resurface--leitner-find-item (group-name key)
  "Return the item in GROUP-NAME with KEY, or nil."
  (seq-find (lambda (it) (equal (resurface--item-key it) key))
            (resurface--leitner-group-items group-name)))

;; setcdr+assq mutates in-place: gethash returns the actual cons-cell list
;; stored in the hash table, so setcdr on one of its cells updates it too

(defun resurface--leitner-set-group-items (group-name items)
  "Replace the items list of GROUP-NAME with ITEMS (mutates in-place)."
  (let ((g (gethash group-name (resurface--leitner-groups-ht))))
    (when g (setcdr (assq :items g) items))))

(defun resurface--leitner-prepend-item (group-name item)
  "Add ITEM to the front of GROUP-NAME's items list."
  (resurface--leitner-get-or-create-group group-name)
  (resurface--leitner-set-group-items
   group-name (cons item (resurface--leitner-group-items group-name))))

(defun resurface--leitner-replace-item (group-name key new-item)
  "Replace the item with KEY in GROUP-NAME with NEW-ITEM."
  (resurface--leitner-set-group-items
   group-name
   (mapcar (lambda (it)
             (if (equal (resurface--item-key it) key) new-item it))
           (resurface--leitner-group-items group-name))))

(defun resurface--remove-item (group-name key)
  "Remove the item with KEY from GROUP-NAME."
  (resurface--leitner-set-group-items
   group-name
   (seq-remove (lambda (it) (equal (resurface--item-key it) key))
               (resurface--leitner-group-items group-name))))

(defun resurface--remove-path (group-name path)
  "Remove every item and tracked source for PATH from GROUP-NAME."
  (resurface--leitner-set-group-items
   group-name
   (seq-remove (lambda (it) (equal (resurface--get it :path) path))
               (resurface--leitner-group-items group-name)))
  (when (resurface--group-source group-name path)
    (resurface--put-source group-name path nil)))

(defun resurface--mark-dirty ()
  "Mark the index as having an unsaved change."
  (resurface--ensure-data)
  (setcdr (assq :dirty resurface--data) t))

(defun resurface--persist ()
  "Mark the index dirty and write it to disk."
  (resurface--mark-dirty)
  (resurface-save))

(defun resurface--leitner-all-pairs ()
  "All (group-name . item-alist) pairs across every group."
  (resurface--collection-all-pairs (resurface--leitner-groups-ht)))

(defun resurface--leitner-due-pairs (&optional group-name)
  "Eligible (group . item) pairs, optionally only from GROUP-NAME."
  (resurface--collection-filter-pairs
   (resurface--leitner-groups-ht) #'resurface--item-eligible-p group-name))

(defun resurface--leitner-parked-pairs (&optional group-name)
  "Parked (group . item) pairs, optionally only from GROUP-NAME."
  (resurface--collection-filter-pairs
   (resurface--leitner-groups-ht)
   #'resurface--leitner-item-parked-p group-name))

(defun resurface--leitner-group-next-due-str (active)
  "Return when the next of the unparked ACTIVE items becomes eligible."
  (cond
   ((null active) "—")
   ((seq-some #'resurface--item-eligible-p active)
    (propertize "now" 'face 'warning))
   (t (let ((d (apply #'min (mapcar #'resurface--item-days-until-eligible
                                    active))))
        (propertize (if (< d 1) "<1d" (format "%dd" (ceiling d)))
                    'face 'font-lock-keyword-face)))))

(defun resurface--leitner-path-registered-p (path &optional group-name)
  "Non-nil if PATH is a whole-file item, optionally in GROUP-NAME."
  (let ((key (list (expand-file-name path))))
    (seq-find
     (lambda (pair)
       (and (or (null group-name) (equal (car pair) group-name))
            (equal (resurface--item-key (cdr pair)) key)))
     (resurface--leitner-all-pairs))))


;; ===========================================================================
;;  Persistence
;;
;; read with json-key-type 'string so object keys come back as plain
;; strings.  On write, json-encode calls symbol-name on symbol keys, so a
;; symbol-keyed alist serialises fine as-is

(defun resurface--empty-data ()
  "Return a fresh, empty index data structure."
  (list (cons :groups           (make-hash-table :test #'equal))
        (cons :dirty            nil)))

(defun resurface--json-safe-alist (val)
  "Return VAL if it's usable as an alist (a proper list, including nil)."
  (if (listp val) val nil))

(defconst resurface--index-version 6
  "Version number of the JSON index format.")

(defun resurface--bool (val)
  "Encode VAL as a JSON boolean."
  (if val t :json-false))

(defun resurface--true-p (val)
  "Non-nil when decoded JSON VAL is truthy (not null and not false)."
  (and val (not (eq val :json-false))))

(defun resurface--item->json (item)
  "Convert ITEM to a JSON-encodable alist."
  (append
   (list (cons 'path         (resurface--get item :path))
         (cons 'kind         (symbol-name (resurface--get item :kind)))
         (cons 'shelf        (resurface--get item :shelf))
         (cons 'last_seen    (resurface--get item :last-seen))
         (cons 'snooze_until (resurface--get item :snooze-until))
         (cons 'parked       (resurface--bool (resurface--get item :parked)))
         (cons 'added        (resurface--get item :added)))
   (when (resurface--heading-p item)
     (list (cons 'heading_id   (resurface--get item :heading-id))
           (cons 'outline_path (vconcat (resurface--get item :outline-path)))
           (cons 'title        (resurface--get item :title))))))

(defun resurface--source->json (source)
  "Convert tracked SOURCE to a JSON-encodable alist."
  (list (cons 'path      (resurface--get source :path))
        (cons 'max_level (resurface--get source :max-level))
        (cons 'auto_sync (resurface--bool (resurface--get source :auto-sync)))
        (cons 'ignored   (vconcat (resurface--get source :ignored)))))

(defun resurface--json->source (raw)
  "Parse the tracked source RAW."
  (list (cons :path      (cdr (assoc "path" raw)))
        (cons :max-level (cdr (assoc "max_level" raw)))
        (cons :auto-sync (resurface--true-p (cdr (assoc "auto_sync" raw))))
        (cons :ignored   (append (cdr (assoc "ignored" raw)) nil))))

(defun resurface--data->json-sexp ()
  "Convert `resurface--data' to a JSON-encodable sexp."
  (let (groups-list)
    (maphash
     (lambda (gname g)
       (push (cons gname
                   (list (cons 'name gname)
                         (cons 'feynman
                               (resurface--bool (resurface--get g :feynman)))
                         (cons 'items
                               (vconcat (mapcar #'resurface--item->json
                                                (resurface--get g :items))))
                         (cons 'tracked_sources
                               (vconcat
                                (mapcar #'resurface--source->json
                                        (resurface--get g :tracked-sources))))))
             groups-list))
     (resurface--leitner-groups-ht))
    (list (cons 'version resurface--index-version)
          (cons 'groups (sort groups-list
                              (lambda (x y) (string< (car x) (car y))))))))

(defun resurface--nearest-shelf (days)
  "Shelf whose cadence is closest to DAYS, compared as a ratio."
  (let (best best-dist)
    (dolist (shelf resurface-shelves)
      (let ((dist (abs (log (/ (float (max 1 (cdr shelf))) (max 1 days))))))
        (when (or (null best-dist) (< dist best-dist))
          (setq best (car shelf) best-dist dist))))
    best))

(defun resurface--json->item-v6 (raw)
  "Parse the version 6 item RAW."
  (list (cons :path         (cdr (assoc "path" raw)))
        (cons :kind         (if (equal (cdr (assoc "kind" raw)) "heading")
                                'heading 'file))
        (cons :heading-id   (cdr (assoc "heading_id" raw)))
        (cons :outline-path (append (cdr (assoc "outline_path" raw)) nil))
        (cons :title        (cdr (assoc "title" raw)))
        (cons :shelf        (or (cdr (assoc "shelf" raw))
                                resurface-default-shelf))
        (cons :last-seen    (or (cdr (assoc "last_seen" raw)) 0))
        (cons :snooze-until (or (cdr (assoc "snooze_until" raw)) 0))
        (cons :parked       (resurface--true-p (cdr (assoc "parked" raw))))
        (cons :added        (or (cdr (assoc "added" raw)) 0))))

(defun resurface--json->item-legacy (raw intervals)
  "Migrate the pre-version-6 item RAW.
INTERVALS is the box interval vector the old index was saved with.
A graduated item becomes parked.  A paused (Partial) item stays
snoozed until its old date and then counts as not yet read, because
Partial overwrote the time of the last full review."
  (let* ((n      (length intervals))
         (box    (max 1 (min n (or (cdr (assoc "box" raw)) 1))))
         (grad   (cdr (assoc "graduated" raw)))
         (paused (resurface--true-p (cdr (assoc "paused" raw))))
         (seen   (or (cdr (assoc "last_reviewed" raw)) 0)))
    (list (cons :path         (cdr (assoc "path" raw)))
          (cons :kind         'file)
          (cons :heading-id   nil)
          (cons :outline-path nil)
          (cons :title        nil)
          (cons :shelf        (resurface--nearest-shelf
                               (aref intervals (1- box))))
          (cons :last-seen    (if paused 0 seen))
          (cons :snooze-until (if paused
                                  (or (cdr (assoc "next_review" raw)) 0)
                                0))
          (cons :parked       (resurface--true-p grad))
          (cons :added        (or (cdr (assoc "added" raw)) 0)))))

(defun resurface--json-sexp->data (sexp)
  "Parse SEXP (from `json-read' with string keys) into internal data."
  (let* ((ht (make-hash-table :test #'equal))
         (version (or (cdr (assoc "version" sexp)) 1))
         (saved (cdr (assoc "box_intervals" sexp)))
         (intervals (if (and (vectorp saved) (> (length saved) 0))
                        saved
                      [1 3 7 14 30 60 90])))
    (when (> version resurface--index-version)
      (error "Index version %s is newer than this resurface.el" version))
    (dolist (group-pair (resurface--json-safe-alist
                         (cdr (assoc "groups" sexp))))
      (let* ((gname (car group-pair))
             (gdata (cdr group-pair))
             (raw-items (append (cdr (assoc "items" gdata)) nil))
             (items (mapcar (lambda (raw)
                              (if (>= version 6)
                                  (resurface--json->item-v6 raw)
                                (resurface--json->item-legacy raw intervals)))
                            raw-items)))
        (puthash gname
                 (list (cons :name gname)
                       (cons :feynman (resurface--true-p
                                       (cdr (assoc "feynman" gdata))))
                       (cons :items items)
                       (cons :tracked-sources
                             (mapcar #'resurface--json->source
                                     (append (cdr (assoc "tracked_sources" gdata))
                                             nil))))
                 ht)))
    (list (cons :groups ht)
          (cons :dirty  nil))))

(defun resurface--backup-legacy-index (file version)
  "Copy FILE, an index of VERSION, aside once before it gets rewritten."
  (when (< version resurface--index-version)
    (let ((backup (format "%s.v%s.bak" file version)))
      (unless (file-exists-p backup)
        (copy-file file backup)
        (message "Resurface: old index backed up to %s"
                 (abbreviate-file-name backup))))))

;;;###autoload
(defun resurface-save ()
  "Save the Resurface index to `resurface-index-file'."
  (interactive)
  (resurface--ensure-data)
  (let* ((full (expand-file-name resurface-index-file))
         (dir  (file-name-directory full))
         (tmp  (concat full ".tmp")))
    (when dir (make-directory dir t))
    (let ((json-encoding-pretty-print t)
          (coding-system-for-write 'utf-8-unix))
      (with-temp-file tmp
        (insert (json-encode (resurface--data->json-sexp)))))
    (rename-file tmp full t)
    (setcdr (assq :dirty resurface--data) nil)
    (message "Resurface: saved to %s" (abbreviate-file-name full))))

;;;###autoload
(defun resurface-load ()
  "Load the Resurface index from `resurface-index-file'.
An unreadable index signals an error and is left alone on disk."
  (interactive)
  (let ((full (expand-file-name resurface-index-file)))
    (if (not (file-exists-p full))
        (progn
          (setq resurface--data (resurface--empty-data))
          (message "Resurface: no index found, starting fresh."))
      (condition-case err
          (let* ((json-object-type 'alist)
                 (json-array-type  'vector)
                 (json-key-type    'string)
                 (sexp (json-read-file full))
                 (data (resurface--json-sexp->data sexp)))
            (resurface--backup-legacy-index
             full (or (cdr (assoc "version" sexp)) 1))
            (setq resurface--data data)
            (message "Resurface: loaded %d group(s)."
                     (hash-table-count (resurface--leitner-groups-ht))))
        (error
         (user-error "Resurface: cannot load %s: %s"
                     full (error-message-string err)))))))

(add-hook 'kill-emacs-hook
          (lambda ()
            (when (and resurface--data (cdr (assq :dirty resurface--data)))
              (resurface-save))))


;; ===========================================================================
;;  Generic Retirement Browser
;;
;; The parked-item browser is built on this: list every item that is out
;; of rotation, let the person send any one of them back, and refresh the
;; owning dashboard when they do.

(cl-defmacro resurface--define-retirement-browser
    (&key mode mode-map mode-lighter filter-var
          browser-command bring-back-command help-command help-prefix
          row-open-command row-open-fn
          buffer-title-fn collection-label item-label state-label
          noun state-verb
          pairs-fn collection-names-fn collection-name-fn item-display-fn
          item-key-fn timestamp-fn find-item-fn replace-item-fn
          bring-back-fn success-message-fn refresh-dashboard-fn)
  "Define a read-only tabulated-list browser for a \"finished\" review state."
  (let* ((column-fn      (intern (format "%s--column-format" mode)))
         (entries-fn     (intern (format "%s--entries" mode)))
         (header-fn      (intern (format "%s--build-header" mode)))
         (collection-key (downcase collection-label))
         (open-hint      (if row-open-command "RET open   " "")))
    `(progn
       (defun ,column-fn ()
         (vector (list ,collection-label 16 t)
                 (list ,item-label       36 t)
                 (list ,state-label      12 t)
                 '("Ago" 6 t)))

       (defun ,entries-fn (&optional collection-name)
         "Build tabulated-list entries, optionally filtered to COLLECTION-NAME."
         (mapcar
          (lambda (pair)
            (let* ((cid  (car pair))
                   (item (cdr pair))
                   (ts   (funcall ,timestamp-fn item)))
              (list (cons cid (funcall ,item-key-fn item))
                    (vector (funcall ,collection-name-fn cid)
                            (funcall ,item-display-fn item)
                            (resurface--format-ts ts)
                            (if (> ts 0) (resurface--age-str ts) "—")))))
          (funcall ,pairs-fn collection-name)))

       (defun ,header-fn (collection-name)
         "Build the header-line string, optionally filtered to COLLECTION-NAME."
         (let ((n (length (funcall ,pairs-fn collection-name))))
           (propertize
            (format "  %d %s %s%s%s   |   %sr unpark   g refresh   q close"
                    n ,state-verb ,noun (if (= n 1) "" "s")
                    (if collection-name (format "  (%s: %s)" ,collection-key collection-name) "")
                    ,open-hint)
            'face '(:inherit shadow :slant italic))))

       (defvar-local ,filter-var nil
         "The collection this browser buffer is filtered to, or nil for all.")

       (defvar ,mode-map
         (let ((map (make-sparse-keymap)))
           (set-keymap-parent map tabulated-list-mode-map)
           ,@(when row-open-command
               `((define-key map (kbd "RET") #',row-open-command)))
           (define-key map (kbd "r") #',bring-back-command)
           (define-key map (kbd "g") #'revert-buffer)
           (define-key map (kbd "q") #'quit-window)
           (define-key map (kbd "?") #',help-command)
           map)
         ,(format "Keymap for `%s'." mode))

       (define-derived-mode ,mode tabulated-list-mode ,mode-lighter
         ,(format "Browse every %s %s and decide whether it stays that way." state-verb noun)
         (setq tabulated-list-format (,column-fn))
         (tabulated-list-init-header))

       ;;;###autoload
       (defun ,browser-command (&optional collection-name)
         ,(format "Browse every %s %s and decide whether it stays retired.
With a prefix argument, limit the browser to one %s instead of every one."
                  state-verb noun collection-key)
         (interactive
          (list (when current-prefix-arg
                  (completing-read ,(format "Limit to %s: " collection-key)
                                    (funcall ,collection-names-fn) nil t))))
         (resurface--ensure-data)
         (let ((buf (get-buffer-create (funcall ,buffer-title-fn collection-name))))
           (with-current-buffer buf
             (,mode)
             (setq ,filter-var collection-name
                   tabulated-list-entries (lambda () (,entries-fn collection-name))
                   header-line-format     (,header-fn collection-name))
             (setq-local revert-buffer-function
                         (lambda (_auto _noconfirm)
                           (setq header-line-format (,header-fn collection-name))
                           (tabulated-list-print t)))
             (tabulated-list-print t))
           (switch-to-buffer buf)))

       ,@(when row-open-command
           `((defun ,row-open-command ()
               ,(format "Open the item under point in `%s'." mode)
               (interactive)
               (let ((id (tabulated-list-get-id)))
                 (when id (funcall ,row-open-fn (car id) (cdr id)))))))

       (defun ,bring-back-command ()
         ,(format "Send the %s under point back into rotation." noun)
         (interactive)
         (let* ((id   (tabulated-list-get-id))
                (cid  (car id))
                (iid  (cdr id))
                (item (funcall ,find-item-fn cid iid)))
           (unless item (user-error "Resurface: no %s on current line" ,noun))
           (funcall ,replace-item-fn cid iid (funcall ,bring-back-fn item))
           (resurface--persist)
           (setq header-line-format (,header-fn ,filter-var))
           (tabulated-list-print t)
           (funcall ,refresh-dashboard-fn)
           (message "%s" (funcall ,success-message-fn item))))

       (defun ,help-command ()
         ,(format "Echo `%s' keybindings." mode)
         (interactive)
         (message ,(format "%s: %sr unpark   g refresh   q close"
                          help-prefix open-hint))))))


;; ===========================================================================
;; Every dashboard and detail-view browser needs a keymap, a mode, and a
;; help command whose text lists that keymap's bindings.Entries and header
;; content stay out of its scope, dashboards vs. detail views compute those too differently

(cl-defmacro resurface--define-list-mode
    (&key mode mode-map mode-lighter keys column-format-fn
          entries header-text dynamic-columns help-command)
  "Define a tabulated-list mode, keymap, and help command."
  `(progn
     (defvar ,mode-map
       (let ((map (make-sparse-keymap)))
         (set-keymap-parent map tabulated-list-mode-map)
         ,@(mapcar (lambda (k) `(define-key map (kbd ,(nth 0 k)) #',(nth 1 k))) keys)
         map)
       ,(format "Keymap for `%s'." mode))

     (define-derived-mode ,mode tabulated-list-mode ,mode-lighter nil
       (setq tabulated-list-format (funcall ,column-format-fn))
       ,@(when entries `((setq tabulated-list-entries ,entries)))
       ,@(when header-text
           `((setq header-line-format
                   (propertize ,header-text 'face '(:inherit shadow :slant italic)))))
       ,@(when dynamic-columns
           `((setq-local revert-buffer-function
                         (lambda (_auto _noconfirm)
                           (resurface--ensure-data)
                           (setq tabulated-list-format (funcall ,column-format-fn))
                           (tabulated-list-init-header)
                           (tabulated-list-print t)))))
       (tabulated-list-init-header))

     (defun ,help-command ()
       "Echo keybindings."
       (interactive)
       (message ,(mapconcat (lambda (k) (nth 2 k))
                             (seq-filter (lambda (k) (nth 2 k)) keys)
                             "  ")))))

(defun resurface--open-list-buffer (name mode-fn)
  "Create/reuse buffer NAME, run MODE-FN in it, print, and switch to it."
  (let ((buf (get-buffer-create name)))
    (with-current-buffer buf
      (funcall mode-fn)
      (tabulated-list-print t))
    (switch-to-buffer buf)))

(defun resurface--refresh-buffer-if-live (name)
  "Redraw buffer NAME's tabulated list if that buffer exists and is live."
  (let ((buf (get-buffer name)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (tabulated-list-print t)))))


;; ===========================================================================
;; A heading item is identified by (PATH . HEADING-ID).  The id is the
;; heading's CUSTOM_ID or ID property if it has one, else a hash of its
;; outline path and title.  Nothing is ever written to the Org file to
;; make an id.  Scanned headings are plists:
;;   :pos :level :title :outline-path :id :ids :prompt

(defun resurface--normalize (string)
  "Fold case and whitespace in STRING for comparison."
  (downcase (string-trim (replace-regexp-in-string "[ \t]+" " " string))))

(defun resurface--clean-title ()
  "Title of the Org heading at point without keywords, tags or cookies."
  (let ((title (substring-no-properties (or (org-get-heading t t t t) ""))))
    (string-trim
     (replace-regexp-in-string
      "[ \t]*\\[[0-9]*\\(?:%\\|/[0-9]*\\)\\]" ""
      (org-link-display-format title)))))

(defun resurface--heading-prompt ()
  "Review prompt of the entry at point, from a property or keyword line."
  (or (org-entry-get (point) "LEITNER_PROMPT")
      (save-excursion
        (let ((end (save-excursion (outline-next-heading) (point))))
          (when (re-search-forward
                 "^[ \t]*#\\+LEITNER_PROMPT:[ \t]*\\(.*\\)$" end t)
            (match-string-no-properties 1))))))

(defun resurface--scan-buffer ()
  "List the headings of the current Org buffer.
The Feynman attempts section is left out."
  (save-excursion
    (save-restriction
      (widen)
      (goto-char (point-min))
      (let ((counts (make-hash-table :test #'equal))
            stack skip-level result)
        (while (re-search-forward "^\\(\\*+\\) " nil t)
          (let ((level (length (match-string 1))))
            (beginning-of-line)
            (when (and skip-level (<= level skip-level))
              (setq skip-level nil))
            (while (and stack (>= (caar stack) level))
              (pop stack))
            (let ((title (resurface--clean-title))
                  (outline (reverse (mapcar #'cdr stack))))
              (when (and (not skip-level)
                         (equal title resurface-leitner-feynman-heading))
                (setq skip-level level))
              (unless skip-level
                (let* ((joined (mapconcat #'resurface--normalize
                                          (append outline (list title)) "\n"))
                       (n (puthash joined (1+ (gethash joined counts 0))
                                   counts))
                       (hash (concat
                              "hash:"
                              (substring (secure-hash
                                          'sha1 (encode-coding-string
                                                 joined 'utf-8))
                                         0 16)
                              (if (> n 1) (format "#%d" n) "")))
                       (custom (org-entry-get (point) "CUSTOM_ID"))
                       (id (org-entry-get (point) "ID"))
                       (ids (delq nil (list (and custom (concat "custom:" custom))
                                            (and id (concat "id:" id))
                                            hash))))
                  (push (list :pos (point) :level level :title title
                              :outline-path outline :id (car ids) :ids ids
                              :prompt (resurface--heading-prompt))
                        result)))
              (push (cons level title) stack)))
          (end-of-line))
        (nreverse result)))))

(defun resurface--scan-file (path)
  "Scan the headings of PATH, preferring a buffer already visiting it."
  (require 'org)
  (let ((buf (find-buffer-visiting path)))
    (if (and buf (with-current-buffer buf (derived-mode-p 'org-mode)))
        (with-current-buffer buf (resurface--scan-buffer))
      (with-temp-buffer
        (insert-file-contents path)
        (delay-mode-hooks (org-mode))
        (resurface--scan-buffer)))))

(defun resurface--same-place-p (item heading)
  "Non-nil when ITEM's outline path and title equal those of HEADING."
  (equal (mapcar #'resurface--normalize
                 (append (resurface--get item :outline-path)
                         (list (resurface--get item :title))))
         (mapcar #'resurface--normalize
                 (append (plist-get heading :outline-path)
                         (list (plist-get heading :title))))))

(defun resurface--match-headings (items headings)
  "Return an alist of (ITEM . HEADING) for the certain matches.
Every item gets a chance to match by id before any matches by outline
path, and no heading is claimed twice."
  (let ((claimed (make-hash-table :test #'eq))
        matches)
    (dolist (test (list (lambda (item h)
                          (member (resurface--get item :heading-id)
                                  (plist-get h :ids)))
                        #'resurface--same-place-p))
      (dolist (item items)
        (unless (assq item matches)
          (let ((h (seq-find (lambda (h)
                               (and (not (gethash h claimed))
                                    (funcall test item h)))
                             headings)))
            (when h
              (puthash h t claimed)
              (push (cons item h) matches))))))
    matches))

(defun resurface--digits (string)
  "The runs of digits in STRING."
  (split-string string "[^0-9]+" t))

(defun resurface--heading-score (item heading)
  "How plausibly HEADING is a renamed or moved ITEM, or nil if not.
Either the title is unchanged, or the parent is unchanged and the title
is similar with the same numbers in it."
  (let* ((a (resurface--normalize (resurface--get item :title)))
         (b (resurface--normalize (plist-get heading :title)))
         (title-sim (- 1.0 (/ (float (string-distance a b))
                              (max 1 (length a) (length b)))))
         (same-parent
          (equal (mapcar #'resurface--normalize
                         (resurface--get item :outline-path))
                 (mapcar #'resurface--normalize
                         (plist-get heading :outline-path)))))
    (when (or (equal a b)
              (and same-parent (>= title-sim 0.6)
                   (equal (resurface--digits a) (resurface--digits b))))
      (+ (* 0.7 title-sim) (if same-parent 0.3 0.0)))))

(defun resurface--best-heading (item headings)
  "The most plausible of HEADINGS for ITEM, or nil."
  (let (best best-score)
    (dolist (h headings)
      (let ((score (resurface--heading-score item h)))
        (when (and score (or (null best) (> score best-score)))
          (setq best h best-score score))))
    best))

(defun resurface--heading-items (gname path)
  "Heading items of group GNAME that live in PATH."
  (seq-filter (lambda (it)
                (and (resurface--heading-p it)
                     (equal (resurface--get it :path) path)))
              (resurface--leitner-group-items gname)))

(defun resurface--locate-heading (gname item)
  "Find the heading of ITEM in group GNAME, or nil.
Without a certain match, accept only a single unclaimed heading with
the same title.  Looser guesses are left to `resurface-healthcheck'."
  (let* ((path (resurface--get item :path))
         (headings (resurface--scan-file path))
         (items (cons item (seq-remove
                            (lambda (it)
                              (equal (resurface--item-key it)
                                     (resurface--item-key item)))
                            (resurface--heading-items gname path))))
         (matches (resurface--match-headings items headings)))
    (or (cdr (assq item matches))
        (let ((same (seq-filter
                     (lambda (h)
                       (and (not (rassq h matches))
                            (equal (resurface--normalize (plist-get h :title))
                                   (resurface--normalize
                                    (resurface--get item :title)))))
                     headings)))
          (and (= (length same) 1) (car same))))))

(defun resurface--reveal-heading (heading)
  "Move to HEADING in the current Org buffer and unfold its subtree."
  (widen)
  (goto-char (plist-get heading :pos))
  (when (derived-mode-p 'org-mode)
    (if (fboundp 'org-fold-show-context)
        (org-fold-show-context)
      (with-no-warnings (org-show-context)))
    (if (fboundp 'org-fold-show-subtree)
        (org-fold-show-subtree)
      (with-no-warnings (org-show-subtree)))))


;; ---------------------------------------------------------------------
;;  Registering headings

(defun resurface--make-heading-item (path heading)
  "Return a never-seen item for HEADING in PATH."
  (resurface--build-item
   (resurface--leitner-make-item path)
   :kind 'heading
   :heading-id (plist-get heading :id)
   :outline-path (plist-get heading :outline-path)
   :title (plist-get heading :title)))

(defun resurface--group-source (gname path)
  "The tracked source of group GNAME for PATH, or nil."
  (seq-find (lambda (s) (equal (resurface--get s :path) path))
            (resurface--get (resurface--leitner-get-group gname)
                            :tracked-sources)))

(defun resurface--put-source (gname path source)
  "Make SOURCE the tracked source for PATH in GNAME; nil removes it."
  (let* ((group (resurface--leitner-get-or-create-group gname))
         (others (seq-remove
                  (lambda (s) (equal (resurface--get s :path) path))
                  (resurface--get group :tracked-sources))))
    (resurface--group-put group :tracked-sources
                          (if source (cons source others) others))))

(defun resurface--ignore-heading (gname path ids)
  "Stop healthcheck in GNAME from offering headings IDS of PATH."
  (let ((source (resurface--group-source gname path)))
    (when source
      (resurface--put-source
       gname path
       (resurface--build-item
        source :ignored
        (seq-uniq (append ids (resurface--get source :ignored))))))))

(defun resurface--unregistered (gname path headings)
  "Those of HEADINGS in PATH that no item of GNAME matches."
  (let ((matches (resurface--match-headings
                  (resurface--heading-items gname path) headings)))
    (seq-remove (lambda (h) (rassq h matches)) headings)))

(defun resurface--add-headings (gname path headings)
  "Add the unregistered ones of HEADINGS in PATH to GNAME; return how many.
Adding a heading by hand also lifts any earlier ignore on it."
  (resurface--leitner-get-or-create-group gname)
  (let* ((all (resurface--scan-file path))
         (ids (mapcar (lambda (h) (plist-get h :id)) headings))
         (new (seq-filter (lambda (h) (member (plist-get h :id) ids))
                          (resurface--unregistered gname path all)))
         (source (resurface--group-source gname path)))
    (dolist (h new)
      (resurface--leitner-prepend-item
       gname (resurface--make-heading-item path h)))
    (when source
      (resurface--put-source
       gname path
       (resurface--build-item
        source :ignored
        (seq-remove (lambda (id) (member id ids))
                    (resurface--get source :ignored)))))
    (length new)))

(defun resurface--read-org-file ()
  "The current Org buffer's file, or one read from the minibuffer."
  (expand-file-name
   (if (and (derived-mode-p 'org-mode) (buffer-file-name))
       (buffer-file-name)
     (read-file-name "Org file: " nil nil t))))

(defun resurface--heading-label (heading)
  "Completion label for HEADING, its full outline path."
  (string-join (append (plist-get heading :outline-path)
                       (list (plist-get heading :title)))
               " / "))

(defun resurface--read-headings (headings)
  "Let the person pick any number of HEADINGS."
  (require 'crm)
  (let (table)
    (dolist (h headings)
      (let* ((base (resurface--heading-label h))
             (label base)
             (n 1))
        (while (assoc label table)
          (setq label (format "%s <%d>" base (cl-incf n))))
        (push (cons label h) table)))
    (setq table (nreverse table))
    (let ((crm-separator "[ \t]*;;[ \t]*"))
      (delq nil
            (mapcar (lambda (label) (cdr (assoc label table)))
                    (completing-read-multiple
                     "Headings (separate with ;;): " table nil t))))))

(defun resurface--report-added (count gname)
  "Save, refresh and report COUNT headings added to GNAME."
  (resurface--persist)
  (resurface--leitner-maybe-refresh-dashboard)
  (resurface--refresh-buffer-if-live
   (format "*Resurface: Leitner: %s*" gname))
  (message "Resurface: added %d heading%s to '%s'."
           count (if (= count 1) "" "s") gname))

;;;###autoload
(defun resurface-add-org-headings (&optional group)
  "Register headings of an Org file as separate items in GROUP.
\"All up to a level\" also tracks the file, so that
`resurface-healthcheck' finds headings written later.  \"Pick\" adds
only what you choose and tracks nothing."
  (interactive)
  (resurface--ensure-data)
  (let* ((path (resurface--read-org-file))
         (headings (or (resurface--scan-file path)
                       (user-error "Resurface: no headings in %s" path)))
         (gname (or group (resurface--leitner-read-group-name)))
         (all (equal (completing-read "Add: " '("all up to a level" "pick")
                                      nil t nil nil "all up to a level")
                     "all up to a level")))
    (if (not all)
        (resurface--report-added
         (resurface--add-headings gname path
                                  (resurface--read-headings headings))
         gname)
      (let* ((n (read-number "Up to level (0 = every level): " 1))
             (max (and (> n 0) n))
             (count (resurface--add-headings
                     gname path
                     (seq-filter (lambda (h)
                                   (or (null max)
                                       (<= (plist-get h :level) max)))
                                 headings))))
        (resurface--put-source
         gname path (list (cons :path path) (cons :max-level max)
                          (cons :auto-sync t) (cons :ignored nil)))
        (resurface--report-added count gname)))))

;;;###autoload
(defun resurface-add-heading-at-point (&optional group)
  "Register the Org heading at point as an item in GROUP."
  (interactive)
  (resurface--ensure-data)
  (unless (and (derived-mode-p 'org-mode) (buffer-file-name))
    (user-error "Resurface: not in an Org file"))
  (let* ((path (expand-file-name (buffer-file-name)))
         (pos (save-excursion
                (unless (ignore-errors (org-back-to-heading t) t)
                  (user-error "Resurface: no heading at point"))
                (point)))
         (heading (or (seq-find (lambda (h) (= (plist-get h :pos) pos))
                                (resurface--scan-buffer))
                      (user-error "Resurface: this heading is not reviewable")))
         (gname (or group (resurface--leitner-read-group-name))))
    (resurface--report-added
     (resurface--add-headings gname path (list heading)) gname)))


;; ===========================================================================
;;  Healthcheck
;;
;; Three passes: missing files, then moved or deleted headings, then new
;; headings in tracked files.  Whatever was decided is saved, even if
;; you quit part way through

(defun resurface--health-files (tally)
  "Ask about each missing file, counting decisions into hash TALLY."
  (let (missing)
    (dolist (gname (resurface--leitner-group-names))
      (dolist (entry (append (resurface--leitner-group-items gname)
                             (resurface--get (resurface--leitner-get-group gname)
                                             :tracked-sources)))
        (let ((path (resurface--get entry :path)))
          (unless (or (file-exists-p path) (member path missing))
            (push path missing)))))
    (dolist (old (nreverse missing))
      (pcase (read-char-choice
              (format "Missing: %s\n  [r]emap  [p]rune  [s]kip? " old)
              '(?r ?p ?s))
        (?r (let ((new (expand-file-name
                        (read-file-name
                         (format "New path for %s: "
                                 (file-name-nondirectory old))
                         (file-name-directory old) nil t))))
              (dolist (gname (resurface--leitner-group-names))
                (dolist (entry (append
                                (resurface--leitner-group-items gname)
                                (resurface--get
                                 (resurface--leitner-get-group gname)
                                 :tracked-sources)))
                  (when (equal (resurface--get entry :path) old)
                    (setcdr (assq :path entry) new))))
              (cl-incf (gethash 'remapped tally 0))))
        (?p (dolist (gname (resurface--leitner-group-names))
              (resurface--remove-path gname old))
            (cl-incf (gethash 'pruned tally 0)))
        (?s (cl-incf (gethash 'skipped tally 0)))))))

(defun resurface--adopt-heading (item heading)
  "Point ITEM at HEADING, keeping its history.  Non-nil if it changed."
  (let (changed)
    (dolist (pair (list (cons :heading-id (plist-get heading :id))
                        (cons :outline-path (plist-get heading :outline-path))
                        (cons :title (plist-get heading :title))))
      (unless (equal (resurface--get item (car pair)) (cdr pair))
        (setcdr (assq (car pair) item) (cdr pair))
        (setq changed t)))
    changed))

(defun resurface--health-headings (gname path headings tally)
  "Reconcile GNAME's heading items in PATH with HEADINGS, using TALLY.
Return the headings held back for items the person skipped."
  (let* ((items (resurface--heading-items gname path))
         (matches (resurface--match-headings items headings))
         (free (seq-remove (lambda (h) (rassq h matches)) headings))
         held)
    (dolist (match matches)
      (when (resurface--adopt-heading (car match) (cdr match))
        (cl-incf (gethash 'refreshed tally 0))))
    (dolist (item (seq-remove (lambda (it) (assq it matches)) items))
      (let* ((guess (resurface--best-heading item free))
             (choice
              (read-char-choice
               (format "Heading not found: %s\n%s  %s[m]anual  [p]rune  [s]kip? "
                       (resurface--heading-label
                        (list :outline-path (resurface--get item :outline-path)
                              :title (resurface--get item :title)))
                       (if guess
                           (format "  Now: %s ?\n" (resurface--heading-label guess))
                         "")
                       (if guess "[r]emap  " ""))
               (if guess '(?r ?m ?p ?s) '(?m ?p ?s)))))
        (when (eq choice ?m)
          (setq guess (car (resurface--read-headings free)))
          (setq choice (if guess ?r ?s)))
        (pcase choice
          (?r (resurface--adopt-heading item guess)
              (setq free (delq guess free))
              (cl-incf (gethash 'remapped tally 0)))
          (?p (resurface--remove-item gname (resurface--item-key item))
              (cl-incf (gethash 'pruned tally 0)))
          (?s (when guess (push guess held))
              (cl-incf (gethash 'skipped tally 0))))))
    held))

(defun resurface--health-new (gname path headings held tally)
  "Offer GNAME the new HEADINGS of tracked PATH, except HELD, using TALLY."
  (let ((source (resurface--group-source gname path)))
    (when (and source (resurface--get source :auto-sync))
      (let* ((max (resurface--get source :max-level))
             (ignored (resurface--get source :ignored))
             (new (seq-filter
                   (lambda (h)
                     (and (or (null max) (<= (plist-get h :level) max))
                          (not (memq h held))
                          (not (seq-intersection (plist-get h :ids) ignored))))
                   (resurface--unregistered gname path headings))))
        (when new
          (pcase (if resurface-healthcheck-auto-add ?a
                   (read-char-choice
                    (format "%d new heading(s) in %s for '%s':\n  %s%s\n[a]dd  [i]gnore for good  [s]kip? "
                            (length new) (file-name-nondirectory path) gname
                            (mapconcat #'resurface--heading-label
                                       (seq-take new 8) "\n  ")
                            (if (> (length new) 8) "\n  ..." ""))
                    '(?a ?i ?s)))
            (?a (cl-incf (gethash 'added tally 0)
                         (resurface--add-headings gname path new)))
            (?i (resurface--ignore-heading
                 gname path (mapcar (lambda (h) (plist-get h :id)) new))
                (cl-incf (gethash 'ignored tally 0)))))))))

;;;###autoload
(defun resurface-healthcheck ()
  "Reconcile the index with the files on disk.
Remap or prune missing files and moved or deleted headings, and pick up
new headings in tracked files."
  (interactive)
  (resurface--ensure-data)
  (let ((tally (make-hash-table)))
    (unwind-protect
        (progn
          (resurface--health-files tally)
          (dolist (gname (resurface--leitner-group-names))
            (let ((paths
                   (seq-uniq
                    (mapcar (lambda (e) (resurface--get e :path))
                            (append
                             (seq-filter #'resurface--heading-p
                                         (resurface--leitner-group-items gname))
                             (resurface--get
                              (resurface--leitner-get-group gname)
                              :tracked-sources))))))
              (dolist (path paths)
                (when (file-exists-p path)
                  (let* ((headings (resurface--scan-file path))
                         (held (resurface--health-headings
                                gname path headings tally)))
                    (resurface--health-new
                     gname path headings held tally)))))))
      (when (> (hash-table-count tally) 0)
        (resurface--persist)
        (resurface--leitner-maybe-refresh-dashboard)))
    (message (concat "Resurface healthcheck: %d added, %d remapped, "
                     "%d refreshed, %d pruned, %d skipped.")
             (gethash 'added tally 0) (gethash 'remapped tally 0)
             (gethash 'refreshed tally 0) (gethash 'pruned tally 0)
             (gethash 'skipped tally 0))))

(define-obsolete-function-alias 'resurface-leitner-healthcheck
  #'resurface-healthcheck "0.4.0")


;; ===========================================================================
;;  Adding / Removing / Resetting Files

(defun resurface--leitner-read-group-name (&optional prompt)
  "PROMPT for a group name with completion."
  (let* ((names   (resurface--leitner-group-names))
         (default resurface-leitner-default-group)
         (pr      (or prompt (format "Group (default %s): " default))))
    (completing-read pr names nil nil nil nil default)))

;; #+LEITNER_PROMPT isn't asked for in batch mode (no sane way to prompt
;; per file across a whole Dired selection), run `resurface-leitner-add-file' again
;; from the file's own buffer afterwards, or add the keyword by hand.
;;;###autoload
(defun resurface-leitner-add-file (&optional file group)
  "Add FILE to GROUP for spaced rereading.
Called interactively from a `dired' buffer, bulk-adds all marked files to
a single group; folders and already-registered files are skipped."
  (interactive)
  (resurface--ensure-data)
  (if (and (called-interactively-p 'any) (derived-mode-p 'dired-mode))
      (let* ((files (seq-filter (lambda (f) (not (file-directory-p f)))
                                (dired-get-marked-files)))
             (_ (unless files (user-error "Leitner: no files marked in Dired")))
             (grp     (resurface--leitner-read-group-name))
             (added   0)
             (skipped 0))
        (dolist (f files)
          (let ((abs (expand-file-name f)))
            (if (resurface--leitner-path-registered-p abs grp)
                (cl-incf skipped)
              (resurface--leitner-prepend-item grp (resurface--leitner-make-item abs))
              (cl-incf added))))
        (when (> added 0)
          (resurface--persist)
          (resurface--leitner-maybe-refresh-dashboard))
        (message "Leitner: added %d file(s) to group '%s'%s."
                 added grp
                 (if (> skipped 0)
                     (format ", skipped %d already registered" skipped)
                   "")))
    (let* ((target (expand-file-name
                    (or file
                        (buffer-file-name)
                        (read-file-name "File to add: " nil nil t))))
           (grp (or group (resurface--leitner-read-group-name)))
           (prompt
            (when (called-interactively-p 'any)
              (let ((s (read-string
                        (format "#+LEITNER_PROMPT for '%s' (RET to skip): "
                                (file-name-nondirectory target)))))
                (unless (string-empty-p s) s)))))
      (if (resurface--leitner-path-registered-p target grp)
          (message "Leitner: '%s' is already in group '%s'."
                   (file-name-nondirectory target) grp)
        (when prompt
          (resurface--leitner-insert-prompt-keyword target prompt))
        (resurface--leitner-prepend-item grp (resurface--leitner-make-item target))
        (resurface--persist)
        (message "Leitner: added '%s' to group '%s' (%s)%s."
                 (file-name-nondirectory target) grp resurface-default-shelf
                 (if prompt " with #+LEITNER_PROMPT" ""))
        (resurface--leitner-maybe-refresh-dashboard)))))

;;;###autoload
(defun resurface-leitner-remove-file (&optional file)
  "Remove FILE from the Leitner index, defaults to the current buffer's file."
  (interactive)
  (resurface--ensure-data)
  (let ((abs (expand-file-name
              (or file (buffer-file-name) (read-file-name "File to remove: ")))))
    (dolist (gname (resurface--leitner-group-names))
      (resurface--remove-path gname abs))
    (resurface--persist)
    (message "Leitner: removed '%s'." (file-name-nondirectory abs))
    (resurface--leitner-maybe-refresh-dashboard)))

;;;###autoload
(defun resurface-leitner-add-group (name)
  "Create a new empty group called NAME."
  (interactive "sNew group name: ")
  (resurface--ensure-data)
  (if (resurface--leitner-get-group name)
      (message "Leitner: group '%s' already exists." name)
    (resurface--leitner-get-or-create-group name)
    (resurface--persist)
    (message "Leitner: group '%s' created." name)
    (resurface--leitner-maybe-refresh-dashboard)))


;; ===========================================================================
;;  Review Session
;;
;; review order: stalest first, see `resurface--rank-pairs'
;;;###autoload
(defun resurface-leitner-start-session (&optional group-name)
  "Start a rereading session with the stalest eligible items.
With a prefix argument, prompt to limit the session to GROUP-NAME."
  (interactive
   (list (when current-prefix-arg
           (completing-read "Limit session to group: "
                            (resurface--leitner-group-names) nil t))))
  (resurface--ensure-data)
  (when (and resurface--leitner-session
             (not (yes-or-no-p
                   "A session is already running.  Start a new one? ")))
    (user-error "Session aborted"))
  (resurface--leitner-end-review-modes)
  (resurface--leitner-feynman-cleanup)
  (let* ((ranked (resurface--rank-pairs
                  (resurface--leitner-due-pairs group-name)))
         (max resurface-leitner-session-max-items)
         (capped (and (integerp max) (> max 0) (> (length ranked) max)))
         (queue (if capped (seq-take ranked max) ranked))
         (gsuffix (if group-name (format " in '%s'" group-name) "")))
    (if (null queue)
        (message "Resurface: nothing to reread%s right now." gsuffix)
      (setq resurface--leitner-session
            (list (cons :queue        queue)
                  (cons :reviewed     0)
                  (cons :total        (length queue))
                  (cons :group-filter group-name)
                  (cons :capped       capped)
                  (cons :missing      0)))
      (message "Resurface: %d item%s%s.  Session starting..."
               (length queue) (if (= (length queue) 1) "" "s") gsuffix)
      (resurface--leitner-session-advance))))

(defun resurface--leitner-session-advance ()
  "Show the front card for the next queue item, or finish the session."
  (let ((queue (cdr (assq :queue resurface--leitner-session))))
    (if (null queue)
        (resurface--leitner-session-finish)
      (let* ((pair (car queue))
             (item (cdr pair)))
        (if (and (file-exists-p (resurface--get item :path))
                 (or (not (resurface--heading-p item))
                     (resurface--locate-heading (car pair) item)))
            (resurface--leitner-show-front-card pair)
          (setcdr (assq :queue resurface--leitner-session) (cdr queue))
          (cl-decf (cdr (assq :total resurface--leitner-session)))
          (cl-incf (cdr (assq :missing resurface--leitner-session)))
          (resurface--leitner-session-advance))))))

(defun resurface--leitner-end-review-modes ()
  "Turn off review mode in every buffer that still has it."
  (dolist (buf (buffer-list))
    (when (buffer-local-value 'resurface-leitner-review-minor-mode buf)
      (with-current-buffer buf
        (resurface-leitner-review-minor-mode -1)))))

(defun resurface--leitner-apply-to-head (outcome)
  "Apply OUTCOME to the item at the head of the queue and drop it.
The item is looked up afresh, so changes made in the dashboard during
the session are kept.  Return the new item, or nil if it was removed."
  (let* ((queue (cdr (assq :queue resurface--leitner-session)))
         (pair  (car queue))
         (gname (car pair))
         (key   (resurface--item-key (cdr pair)))
         (item  (resurface--leitner-find-item gname key))
         (new   (and item (resurface--leitner-item-rate item outcome))))
    (when new
      (resurface--leitner-replace-item gname key new)
      (resurface--mark-dirty))
    (cl-incf (cdr (assq :reviewed resurface--leitner-session)))
    (setcdr (assq :queue resurface--leitner-session) (cdr queue))
    new))

(defun resurface--leitner-session-record (outcome)
  "Record OUTCOME for the current item and advance."
  (unless resurface--leitner-session
    (user-error "Leitner: no active session"))
  (let ((new (resurface--leitner-apply-to-head outcome)))
    (resurface--leitner-feynman-cleanup)
    (resurface--leitner-end-review-modes)
    (message "Leitner: %s  (%d / %d done)"
             (if new (resurface--leitner-outcome-label outcome new)
               "item was removed")
             (cdr (assq :reviewed resurface--leitner-session))
             (cdr (assq :total    resurface--leitner-session)))
    (resurface--leitner-session-advance)))

(defun resurface--leitner-session-finish ()
  "Save and report once every queued item has been handled."
  (let* ((n      (cdr (assq :reviewed resurface--leitner-session)))
         (capped (cdr (assq :capped resurface--leitner-session)))
         (filter (cdr (assq :group-filter resurface--leitner-session)))
         (missing (cdr (assq :missing resurface--leitner-session)))
         (more   (and capped (length (resurface--leitner-due-pairs filter)))))
    (setq resurface--leitner-session nil)
    (resurface-save)
    (resurface-leitner)
    (run-hooks 'resurface-leitner-after-session-hook)
    (message "Leitner: session complete, %d item%s.%s%s Index saved."
             n (if (= n 1) "" "s")
             (if (> missing 0)
                 (format "  %d not found, run `resurface-healthcheck'." missing)
               "")
             (if (and more (> more 0))
                 (format "  %d more available whenever you like." more)
               ""))))


;; ===========================================================================
;;  Front Card: a pause before revealing

(defun resurface--leitner-staleness-str (item)
  "ITEM's staleness for display, or \"new\" if never read."
  (if (= (resurface--get item :last-seen) 0)
      "new"
    (format "%.1fx" (resurface--item-staleness item))))

(defconst resurface--leitner-front-buf "*Resurface: Leitner Review*"
  "Name of the front-card buffer shown before revealing the file.")

(defvar-local resurface--leitner-front-item  nil "Item being previewed.")
(defvar-local resurface--leitner-front-group nil "Group name of the item being previewed.")

(defvar resurface-leitner-front-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "SPC") #'resurface-leitner-front-reveal)
    (define-key map (kbd "s")   #'resurface-leitner-front-skip)
    (define-key map (kbd "q")   #'resurface-leitner-front-quit)
    (define-key map (kbd "?")   #'resurface-leitner-front-help)
    map)
  "Keymap for `resurface-leitner-front-mode'.")

(define-derived-mode resurface-leitner-front-mode special-mode "Resurface-Leitner"
  "Read-only buffer shown before revealing a note file."
  :interactive nil)

(defun resurface--leitner-show-front-card (pair)
  "Display the front card for PAIR (group-name . item-alist)."
  (resurface--leitner-feynman-cleanup)
  (let* ((gname    (car pair))
         (item     (cdr pair))
         (path     (cdr (assq :path item)))
         (shelf    (resurface--get item :shelf))
         (days     (resurface--shelf-days shelf))
         (seen     (resurface--get item :last-seen))
         (reviewed (cdr (assq :reviewed resurface--leitner-session)))
         (total    (cdr (assq :total    resurface--leitner-session)))
         (heading  (and (resurface--heading-p item)
                        (resurface--locate-heading gname item)))
         (fname    (if (resurface--heading-p item)
                       (resurface--get item :title)
                     (file-name-sans-extension
                      (file-name-nondirectory path))))
         (feynman  (resurface--leitner-group-feynman-p gname))
         (buf      (get-buffer-create resurface--leitner-front-buf)))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (resurface-leitner-front-mode)
        (setq resurface--leitner-front-item  item
              resurface--leitner-front-group gname)
        (cl-flet ((ins (str &optional face)
                    (insert (if face (propertize str 'face face) str))))
          (let* ((width   (max 50 (- (window-width) 4)))
                 (rule    (concat "  " (make-string width ?-) "\n")))
            (ins "\n")
            (ins (format "  LEITNER  %d / %d\n" (1+ reviewed) total) '(:weight bold))
            (ins rule 'shadow)
            (ins "\n")
            (ins (format "  Group:          %s%s\n" gname
                        (if feynman (propertize "  [Feynman mode]" 'face 'font-lock-keyword-face) "")))
            (ins (format "  Shelf:          %s  (every %d days)\n" shelf days))
            (ins (format "  Last seen:      %s\n" (resurface--format-ts seen)))
            (ins (format "  Staleness:      %s\n"
                         (resurface--leitner-staleness-str item)))
            (ins "\n\n")
            (ins (concat "  " fname) '(:weight bold :height 1.2))
            (when (resurface--heading-p item)
              (ins (format "\n  %s"
                           (string-join
                            (cons (file-name-nondirectory path)
                                  (resurface--get item :outline-path))
                            " > "))
                   'shadow))
            (ins "\n\n\n")
            ;; The prompt line only appears when one is found in the file.
            (let ((prompt (if (resurface--heading-p item)
                              (plist-get heading :prompt)
                            (resurface--leitner-extract-prompt path))))
              (when (and prompt (not (string-empty-p prompt)))
                (ins "  Prompt / Question:\n" 'shadow)
                (ins (format "  %s\n\n\n" prompt) '(:weight bold :height 1.1))))
            (if feynman
                (progn
                  (ins "  This group requires a Feynman attempt first: jot the file's\n" '(:slant italic))
                  (ins "  main points from memory before you see it.\n" '(:slant italic))
                  (ins "  When ready, press SPC to write your attempt.\n" '(:slant italic)))
              (ins "  Take a moment to notice what you remember before rereading.\n" '(:slant italic))
              (ins "  When ready, press SPC to open your notes.\n" '(:slant italic)))
            (ins "\n")
            (ins "\n")
            (ins rule 'shadow)
            (ins (if feynman
                     "  [SPC] Write attempt     [s] Skip     [q] Quit\n"
                   "  [SPC] Reveal     [s] Skip     [q] Quit\n")
                 'shadow)))
        (goto-char (point-min))))
    (switch-to-buffer buf)))

(defun resurface--leitner-front-open-note (item gname &optional front-buf)
  "Open the note file for ITEM/GNAME and enter review-minor-mode.
Kills FRONT-BUF (Feynman buffer) if given and still live."
  (let ((heading (and (resurface--heading-p item)
                      (resurface--locate-heading gname item))))
    (find-file (resurface--get item :path))
    (when heading
      (resurface--reveal-heading heading))
    (setq-local resurface--leitner-review-item  item)
    (setq-local resurface--leitner-review-group gname)
    (resurface-leitner-review-minor-mode 1)
    (when (and heading resurface-narrow-to-heading
               (derived-mode-p 'org-mode))
      (org-narrow-to-subtree)
      (setq resurface--narrowed t))
    (when (and front-buf (buffer-live-p front-buf))
      (kill-buffer front-buf))
    (run-hooks 'resurface-leitner-before-review-hook)))

(defun resurface-leitner-front-reveal ()
  "Reveal the note file for the current front card."
  (interactive)
  (unless resurface--leitner-front-item
    (user-error "Leitner: no front card active"))
  (let* ((item  resurface--leitner-front-item)
         (gname resurface--leitner-front-group)
         (fc    (current-buffer)))
    (if (resurface--leitner-group-feynman-p gname)
        (resurface--leitner-feynman-begin item gname fc)
      (resurface--leitner-front-open-note item gname fc))))

(defun resurface--leitner-session-skip-current ()
  "Snooze the item at the head of the queue and advance."
  (unless resurface--leitner-session (user-error "Leitner: no active session"))
  (resurface--leitner-apply-to-head 'skip)
  (message "Leitner: skipped for %d days." resurface-skip-days)
  (resurface--leitner-session-advance))

(defun resurface-leitner-front-skip ()
  "Skip the current front card without revealing."
  (interactive)
  (resurface--leitner-session-skip-current))

(defun resurface-leitner-front-quit ()
  "Quit the session from the front card."
  (interactive)
  (when (yes-or-no-p "Quit this Leitner session (Progress so far is saved.)?")
    (resurface--leitner-feynman-cleanup)
    (setq resurface--leitner-session nil)
    (resurface-save)
    (kill-buffer (current-buffer))
    (resurface-leitner)
    (message "Leitner: session ended.  Index saved.")))

(defun resurface-leitner-front-help ()
  "Show front-card keybindings in the echo area."
  (interactive)
  (if (resurface--leitner-group-feynman-p resurface--leitner-front-group)
      (message "Leitner front: [SPC] Write Feynman attempt   [s] Skip   [q] Quit")
    (message "Leitner front: [SPC] Reveal   [s] Skip   [q] Quit")))


;; ===========================================================================
;;  Review Minor Mode: rating from within the note file

(defvar-local resurface--leitner-review-item  nil "Item under review (buffer-local).")
(defvar-local resurface--leitner-review-group nil
  "Group of the item under review (buffer-local).")

(defvar resurface-leitner-review-minor-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c l f") #'resurface-leitner-rate-familiar)
    (define-key map (kbd "C-c l +") #'resurface-leitner-rate-bump-up)
    (define-key map (kbd "C-c l -") #'resurface-leitner-rate-bump-down)
    (define-key map (kbd "C-c l x") #'resurface-leitner-rate-park)
    (define-key map (kbd "C-c l p") #'resurface-leitner-rate-partial)
    (define-key map (kbd "C-c l r") #'resurface-leitner-rate-revised)
    (define-key map (kbd "C-c l s") #'resurface-leitner-rate-skip)
    (define-key map (kbd "C-c l e") #'resurface-leitner-feynman-attempt)
    (define-key map (kbd "C-c l q") #'resurface-leitner-quit-session)
    (define-key map (kbd "C-c l ?") #'resurface-leitner-review-help)
    map)
  "Keymap active while reviewing a revealed note file.")

(define-minor-mode resurface-leitner-review-minor-mode
  "Active while a note file is open for review.
The file is fully editable, so you can revise freely and rate your
familiarity with it when done."
  :lighter " Resurface-Leitner"
  :keymap resurface-leitner-review-minor-mode-map
  (if resurface-leitner-review-minor-mode
      (progn
        (setq header-line-format (resurface--leitner-build-review-header))
        (add-hook 'kill-buffer-hook #'resurface--leitner-on-review-buffer-kill nil t))
    (kill-local-variable 'header-line-format)
    (when resurface--narrowed
      (widen)
      (setq resurface--narrowed nil))
    (remove-hook 'kill-buffer-hook #'resurface--leitner-on-review-buffer-kill t)))

(defun resurface--leitner-build-review-header ()
  "Construct the header line for the item currently under review."
  (when (and resurface--leitner-review-item resurface--leitner-session)
    (let ((item resurface--leitner-review-item)
          (reviewed (cdr (assq :reviewed resurface--leitner-session)))
          (total    (cdr (assq :total    resurface--leitner-session))))
      (concat
       (propertize (format " LEITNER  %d/%d " (1+ reviewed) total)
                   'face '(:weight bold))
       (propertize (format "  %s" resurface--leitner-review-group)
                   'face 'mode-line)
       (propertize (format "  %s  seen %s  "
                           (resurface--get item :shelf)
                           (resurface--format-ts
                            (resurface--get item :last-seen)))
                   'face '(:slant italic))
       (propertize (concat "  C-c l: f Reread  + Sooner  - Later  p Partial"
                           "  r Revised  s Skip  x Park  e Feynman  q Quit")
                   'face '(:inherit shadow))))))

(defun resurface--leitner-on-review-buffer-kill ()
  "Warn when a review buffer is killed mid-session."
  (when (and resurface-leitner-review-minor-mode resurface--leitner-session)
    (resurface--leitner-feynman-cleanup)
    (message "Leitner: review buffer killed, use M-x resurface-leitner-start-session to resume.")))

;;;###autoload
(defun resurface-leitner-rate-familiar ()
  "Mark the current item as reread; it keeps its shelf."
  (interactive)
  (resurface--leitner-session-record 'reread))

;;;###autoload
(defun resurface-leitner-rate-bump-up ()
  "Mark as reread and move to the next tighter shelf."
  (interactive)
  (resurface--leitner-session-record 'bump-up))

;;;###autoload
(defun resurface-leitner-rate-bump-down ()
  "Mark as reread and move to the next looser shelf."
  (interactive)
  (resurface--leitner-session-record 'bump-down))

;;;###autoload
(defun resurface-leitner-rate-park ()
  "Park the current item, taking it out of rotation until unparked."
  (interactive)
  (resurface--leitner-session-record 'park))

;;;###autoload
(defun resurface-leitner-rate-partial ()
  "Rate current review item PARTIAL: only read part of it, or ran out of time.
Shelf and last-seen date are untouched; it is offered again tomorrow."
  (interactive)
  (resurface--leitner-session-record 'partial))

;;;###autoload
(defun resurface-leitner-rate-revised ()
  "Rate current review item REVISED: you revised or added to your notes.
Unlike `resurface-leitner-rate-partial' this counts as a completed
reread, and the item keeps its shelf."
  (interactive)
  (resurface--leitner-session-record 'revised))

;;;###autoload
(defun resurface-leitner-rate-skip ()
  "Skip the current item for `resurface-skip-days' days."
  (interactive)
  (resurface--leitner-session-record 'skip))

;;;###autoload
(defun resurface-leitner-quit-session ()
  "End the current review session early and save progress."
  (interactive)
  (when (yes-or-no-p "Quit this Leitner session  (Progress so far is saved.)?")
    (resurface--leitner-feynman-cleanup)
    (resurface--leitner-end-review-modes)
    (setq resurface--leitner-session nil)
    (resurface-save)
    (resurface-leitner)
    (message "Leitner: session ended.  Index saved.")))

(defun resurface-leitner-review-help ()
  "Echo review keybindings in minibuffer."
  (interactive)
  (message (concat "Leitner: C-c l f Reread  + Sooner  - Later  p Partial"
                   "  r Revised  s Skip  x Park  e Feynman  q Quit  ? Help")))


;; ===========================================================================
;;  Feynman Attempt
;;
;;      SPC on the front card opens the scratch pad BEFORE the note is
;;      revealed at all, so there is nothing to peek at.  Finishing the
;;      attempt is what reveals the note, side by side with the buffer
;;      you just wrote in.
;;
;;  Either way, one attempt lives at a time and it is cleared whenever
;;  the session advances to a new item, so nothing bleeds between cards

(defconst resurface--leitner-feynman-buf "*Resurface: Feynman Attempt*"
  "Name of the scratch buffer for a Feynman-style recall attempt.")

(defvar-local resurface--leitner-feynman-source-buffer nil
  "The note buffer this Feynman scratch buffer belongs to.")
(defvar-local resurface--leitner-feynman-source-path nil
  "Path of the note file this Feynman scratch buffer belongs to.")
(defvar-local resurface--leitner-feynman-item nil
  "Item this attempt is for, needed to reveal it once pending.")
(defvar-local resurface--leitner-feynman-title nil
  "Heading title this attempt is about, nil for a whole file.")
(defvar-local resurface--leitner-feynman-group nil
  "Group name of the item this attempt is for.")
(defvar-local resurface--leitner-feynman-pending-reveal nil
  "Non-nil while this is a forced, pre-reveal attempt with no note open yet.
Once revealed (by saving or discarding) this is set back to nil.")

(defvar resurface-leitner-feynman-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-c") #'resurface-leitner-feynman-save)
    (define-key map (kbd "C-c C-k") #'resurface-leitner-feynman-discard)
    (define-key map (kbd "C-c C-s") #'resurface-leitner-feynman-skip)
    (define-key map (kbd "C-c C-q") #'resurface-leitner-feynman-quit)
    map)
  "Keymap for `resurface-leitner-feynman-mode'.")

(define-minor-mode resurface-leitner-feynman-mode
  "Minor mode for the scratch buffer used for a Feynman-style recall attempt.
Write what you remember of the note's main points, in your own words,
without checking the source."
  :lighter " Feynman"
  :keymap resurface-leitner-feynman-mode-map)

(defun resurface--leitner-feynman-clean-text (raw)
  "Strip the leading instructional comment lines from RAW attempt text."
  (string-trim
   (mapconcat #'identity
              (seq-remove (lambda (line) (string-prefix-p "# " line))
                          (split-string raw "\n"))
              "\n")))

(defun resurface--leitner-feynman-cleanup ()
  "Kill any live Feynman scratch buffer, discarding an unsaved attempt.
Called whenever the review session moves on, so a half-written attempt
never carries over to the next card."
  (let ((buf (get-buffer resurface--leitner-feynman-buf)))
    (when (buffer-live-p buf)
      (let ((win (get-buffer-window buf))
            (kill-buffer-query-functions nil))
        (kill-buffer buf)
        (when (window-live-p win) (delete-window win))))))

(defun resurface--leitner-feynman-append-to-note (note-buffer text &optional title)
  "Append TEXT to NOTE-BUFFER under `resurface-leitner-feynman-heading'.
TITLE names the heading item the attempt is about."
  (with-current-buffer note-buffer
    (save-excursion
      (save-restriction
        (widen)
        (goto-char (point-min))
        (if (re-search-forward
             (format "^\\(\\*+\\)[ \t]+%s[ \t]*$"
                     (regexp-quote resurface-leitner-feynman-heading))
             nil t)
            (let ((level (length (match-string 1))))
              (if (re-search-forward
                   (format "^\\*\\{1,%d\\} " level) nil t)
                  (goto-char (match-beginning 0))
                (goto-char (point-max))))
          (goto-char (point-max))
          (unless (bolp) (insert "\n"))
          (insert (format "\n* %s\n" resurface-leitner-feynman-heading)))
        (unless (bolp) (insert "\n"))
        (insert (format "** [%s]%s\n%s\n"
                        (format-time-string "%Y-%m-%d %a %H:%M")
                        (if title (concat " " title) "")
                        text))))
    (save-buffer)))

(defun resurface--leitner-feynman-begin (item gname front-buf)
  "Open the forced, pre-reveal Feynman pad for ITEM/GNAME.
FRONT-BUF (the front card) is killed once the pad is up."
  (let* ((path (cdr (assq :path item)))
         (buf  (get-buffer-create resurface--leitner-feynman-buf)))
    (with-current-buffer buf
      (let ((inhibit-read-only t)) (erase-buffer))
      (org-mode)
      (resurface-leitner-feynman-mode 1)
      (setq resurface--leitner-feynman-item            item
            resurface--leitner-feynman-group           gname
            resurface--leitner-feynman-source-path     path
            resurface--leitner-feynman-title           (resurface--get item :title)
            resurface--leitner-feynman-source-buffer   nil
            resurface--leitner-feynman-pending-reveal  t)
      (insert (format "# Feynman attempt (required): %s\n"
                      (resurface--item-name item)))
      (insert "# From memory, in your own words, the note isn't open yet.\n")
      (insert "# C-c C-c saves this and reveals the note, side by side.\n")
      (insert "# C-c C-k reveals without saving.  C-c C-s skips this card.  C-c C-q quits.\n\n"))
    (when (buffer-live-p front-buf) (kill-buffer front-buf))
    (delete-other-windows)
    (switch-to-buffer buf)))

;;;###autoload
(defun resurface-leitner-feynman-attempt ()
  "Open a scratch buffer for an Feynman-style recall attempt."
  (interactive)
  (unless resurface-leitner-review-minor-mode
    (user-error "Leitner: not currently reviewing a file"))
  (let* ((source-buf (current-buffer))
         (path       (buffer-file-name source-buf))
         (item       resurface--leitner-review-item)
         (buf        (get-buffer-create resurface--leitner-feynman-buf))
         (fresh      (= (buffer-size buf) 0)))
    (with-current-buffer buf
      (when fresh (org-mode))
      (resurface-leitner-feynman-mode 1)
      (setq resurface--leitner-feynman-title          (resurface--get item :title)
            resurface--leitner-feynman-source-buffer  source-buf
            resurface--leitner-feynman-source-path    path
            resurface--leitner-feynman-item            nil
            resurface--leitner-feynman-group           nil
            resurface--leitner-feynman-pending-reveal  nil)
      (when fresh
        (insert (format "# Feynman attempt: %s\n" (resurface--item-name item)))
        (insert "# From memory, in your own words, don't peek at the note.\n")
        (insert "# C-c C-c saves to the note and closes.  C-c C-k discards.\n\n")))
    (display-buffer
     buf
     '((display-buffer-in-side-window)
       (side . right)
       (window-width . 0.45)))
    (select-window (get-buffer-window buf))))

(defun resurface-leitner-feynman-discard ()
  "Discard the current Feynman attempt without saving."
  (interactive)
  (let ((pending (bound-and-true-p resurface--leitner-feynman-pending-reveal)))
    (when (yes-or-no-p (if pending
                           "Reveal without saving this attempt? "
                         "Discard this Feynman attempt? "))
      (if pending
          (resurface--leitner-feynman-reveal-and-keep)
        (resurface--leitner-feynman-cleanup)))))

(defun resurface--leitner-feynman-reveal-and-keep ()
  "Reveal the pending attempt's note, keeping this buffer for comparison."
  (let ((feynman-buf (current-buffer))
        (item        resurface--leitner-feynman-item)
        (gname       resurface--leitner-feynman-group))
    (delete-other-windows)
    (resurface--leitner-front-open-note item gname)
    (let ((note-buf (current-buffer)))
      (display-buffer feynman-buf
                       '((display-buffer-in-side-window)
                         (side . right)
                         (window-width . 0.45)))
      (with-current-buffer feynman-buf
        (setq resurface--leitner-feynman-source-buffer  note-buf
              resurface--leitner-feynman-pending-reveal nil)))))

(defun resurface-leitner-feynman-save ()
  "Append the current Feynman attempt to the end of its source note.
Inserted as a dated subheading under `resurface-leitner-feynman-heading',
which is created at the end of the file the first time an attempt is saved."
  (interactive)
  (let ((pending (bound-and-true-p resurface--leitner-feynman-pending-reveal))
        (text    (resurface--leitner-feynman-clean-text (buffer-string))))
    (if pending
        (progn
          (unless (string-empty-p text)
            (resurface--leitner-feynman-append-to-note
             (find-file-noselect resurface--leitner-feynman-source-path) text
             resurface--leitner-feynman-title))
          (resurface--leitner-feynman-reveal-and-keep)
          (message "Feynman: %s"
                   (if (string-empty-p text) "revealed (nothing written)." "saved and revealed.")))
      (unless (buffer-live-p resurface--leitner-feynman-source-buffer)
        (user-error "Feynman: the original note buffer isn't open anymore"))
      (when (string-empty-p text)
        (user-error "Feynman: nothing written yet"))
      (resurface--leitner-feynman-append-to-note
       resurface--leitner-feynman-source-buffer text
       resurface--leitner-feynman-title)
      (message "Feynman: attempt saved to %s"
               (file-name-nondirectory resurface--leitner-feynman-source-path))
      (resurface--leitner-feynman-cleanup))))

(defun resurface-leitner-feynman-skip ()
  "Skip this card entirely, before its note has ever been revealed."
  (interactive)
  (unless (bound-and-true-p resurface--leitner-feynman-pending-reveal)
    (user-error "Feynman: nothing to skip here, use C-c l s in the note buffer"))
  (resurface--leitner-feynman-cleanup)
  (resurface--leitner-session-skip-current))

(defun resurface-leitner-feynman-quit ()
  "Quit the session, before this card's note has ever been revealed."
  (interactive)
  (unless (bound-and-true-p resurface--leitner-feynman-pending-reveal)
    (user-error "Feynman: nothing to quit here, use C-c l q in the note buffer"))
  (when (yes-or-no-p "Quit this Leitner session (Progress so far is saved.)?")
    (resurface--leitner-feynman-cleanup)
    (setq resurface--leitner-session nil)
    (resurface-save)
    (resurface-leitner)
    (message "Leitner: session ended.  Index saved.")))

;; ===========================================================================
;;  Dashboard, main entry point showing each group

(defun resurface--leitner-menu-format ()
  "Column format vector, one column per shelf in `resurface-shelves'."
  (vconcat
   (list (list "Group"  22 t)
         (list "FM"      3 t)
         (list "Items"   6 t)
         (list "Ready"   6 t)
         (list "Snooze"  7 t)
         (list "Next"    6 t))
   (mapcar (lambda (name)
             (list (capitalize name) (max 5 (1+ (length name))) t))
           (resurface--shelf-names))
   (list (list "Parked" 7 t))))

(resurface--define-list-mode
 :mode              resurface-leitner-menu-mode
 :mode-map          resurface-leitner-menu-mode-map
 :mode-lighter      "Leitner"
 :column-format-fn  #'resurface--leitner-menu-format
 :entries           #'resurface--leitner-menu-entries
 :header-text       "  Leitner: press ? for keybindings"
 :dynamic-columns   t
 :help-command      resurface-leitner-menu-help
 :keys (("RET" resurface-leitner-menu-view-group    "RET view")
        ("r"   resurface-leitner-menu-start-session "r review")
        ("s"   resurface-leitner-start-session      "s review-all")
        ("P"   resurface-leitner-review-parked      "P parked")
        ("a"   resurface-leitner-add-file           "a add-file")
        ("H"   resurface-add-org-headings           "H add-headings")
        ("A"   resurface-leitner-add-group          "A new-group")
        ("R"   resurface-leitner-menu-rename-group  "R rename")
        ("F"   resurface-leitner-menu-toggle-feynman "F feynman")
        ("d"   resurface-leitner-menu-delete-group  "d delete")
        ("S"   resurface-save                       "S save")
        ("g"   revert-buffer                        "g refresh")
        ("?"   resurface-leitner-menu-help          nil)))

(defun resurface--leitner-menu-entries ()
  "Tabulated-list entries for the dashboard."
  (resurface--ensure-data)
  (mapcar
   (lambda (gname)
     (let* ((items  (resurface--leitner-group-items gname))
            (active (seq-remove #'resurface--leitner-item-parked-p items))
            (ready  (seq-count #'resurface--item-eligible-p active))
            (snooze (seq-count #'resurface--item-snoozed-p active))
            (parked (- (length items) (length active))))
       (list gname
             (vconcat
              (list gname
                    (if (resurface--leitner-group-feynman-p gname)
                        (propertize "F" 'face 'font-lock-keyword-face)
                      "")
                    (number-to-string (length items))
                    (if (> ready 0)
                        (propertize (number-to-string ready) 'face 'warning)
                      "0")
                    (number-to-string snooze)
                    (resurface--leitner-group-next-due-str active))
              (mapcar
               (lambda (name)
                 (number-to-string
                  (seq-count
                   (lambda (it)
                     ;; unknown shelves count under the default one
                     (equal name (if (assoc (resurface--get it :shelf)
                                            resurface-shelves)
                                     (resurface--get it :shelf)
                                   resurface-default-shelf)))
                   active)))
               (resurface--shelf-names))
              (list (number-to-string parked))))))
   (resurface--leitner-group-names)))

;;;###autoload
(defun resurface-leitner ()
  "Open the Leitner group dashboard (whole-file review)."
  (interactive)
  (resurface--ensure-data)
  (resurface--open-list-buffer "*Resurface: Leitner*" #'resurface-leitner-menu-mode))

(defun resurface-leitner-menu-view-group ()
  "Open the detail view for the group on this dashboard line."
  (interactive)
  (let ((gname (tabulated-list-get-id)))
    (when gname (resurface-leitner-view-group gname))))

(defun resurface-leitner-menu-start-session ()
  "Start a review session for the group on this dashboard line."
  (interactive)
  (let ((gname (tabulated-list-get-id)))
    (when gname (resurface-leitner-start-session gname))))

(defun resurface-leitner-menu-delete-group ()
  "Delete the group on this line, with confirmation."
  (interactive)
  (let ((gname (tabulated-list-get-id)))
    (when (and gname
               (yes-or-no-p (format "Delete group '%s' and all its entries? " gname)))
      (remhash gname (resurface--leitner-groups-ht))
      (resurface--persist)
      (tabulated-list-print t))))

(defun resurface-leitner-menu-toggle-feynman ()
  "Toggle Feynman mode for the group on this dashboard line."
  (interactive)
  (let ((gname (tabulated-list-get-id)))
    (unless gname (user-error "Leitner: no group on current line"))
    (resurface--leitner-set-group-feynman
     gname (not (resurface--leitner-group-feynman-p gname)))
    (resurface--persist)
    (tabulated-list-print t)
    (message "Leitner: Feynman mode %s for '%s'."
             (if (resurface--leitner-group-feynman-p gname) "enabled" "disabled")
             gname)))

(defun resurface-leitner-menu-rename-group ()
  "Rename the group on this dashboard line."
  (interactive)
  (let ((old-name (tabulated-list-get-id)))
    (unless old-name
      (user-error "Leitner: no group on current line"))
    (let ((new-name (string-trim (read-string (format "Rename group '%s' to: " old-name) old-name))))
      (cond
       ((string-empty-p new-name)
        (user-error "Leitner: group name cannot be empty"))
       ((equal old-name new-name)
        (message "Leitner: name unchanged."))
       ((resurface--leitner-get-group new-name)
        (user-error "Leitner: group '%s' already exists" new-name))
       (t
        (let ((group-alist (resurface--leitner-get-group old-name)))
          (setcdr (assq :name group-alist) new-name)
          (puthash new-name group-alist (resurface--leitner-groups-ht)) ; move to new hash key
          (remhash old-name (resurface--leitner-groups-ht))
          (let ((detail-buf (get-buffer (format "*Resurface: Leitner: %s*" old-name))))
            (when detail-buf
              (with-current-buffer detail-buf
                (setq resurface--leitner-gv-group new-name)
                (rename-buffer (format "*Resurface: Leitner: %s*" new-name) t)
                (setq header-line-format (resurface--leitner-gv-build-header new-name))
                (tabulated-list-print t))))
          (resurface--persist)
          (tabulated-list-print t)
          (message "Leitner: group renamed to '%s'." new-name)))))))

(defun resurface--leitner-maybe-refresh-dashboard ()
  "Silently refresh the dashboard buffer if it is alive."
  (resurface--refresh-buffer-if-live "*Resurface: Leitner*"))


;; ===========================================================================
;;  Group Detail View  (file list + status for one group)

(defun resurface--leitner-gv-column-format ()
  "Column format vector for the group detail view."
  (vector
   '("Item"       40 t)
   '("Shelf"       7 t)
   '("Last Seen"  11 t)
   '("Staleness"   9 nil)
   '("Status"     16 nil)))

(resurface--define-list-mode
 :mode              resurface-leitner-group-view-mode
 :mode-map          resurface-leitner-group-view-mode-map
 :mode-lighter      "Resurface-Leitner-Group"
 :column-format-fn  #'resurface--leitner-gv-column-format
 :help-command      resurface-leitner-gv-help
 :keys (("RET" resurface-leitner-gv-open-file  "RET open")
        ("r"   resurface-leitner-gv-reset-file "r reset")
        ("s"   resurface-leitner-gv-set-shelf  "s shelf")
        ("p"   resurface-leitner-gv-toggle-park "p park")
        ("d"   resurface-leitner-gv-remove-file "d remove")
        ("a"   resurface-leitner-gv-add-file   "a add")
        ("H"   resurface-leitner-gv-add-headings "H headings")
        ("q"   quit-window                     "q close")
        ("?"   resurface-leitner-gv-help       nil)))

(defun resurface--leitner-gv-build-header (group-name)
  "Header-line string for the GROUP-NAME detail view."
  (let* ((items  (resurface--leitner-group-items group-name))
         (parked (seq-count #'resurface--leitner-item-parked-p items))
         (ready  (seq-count #'resurface--item-eligible-p items)))
    (propertize
     (format (concat "  %s   |   %d active  %d parked   |   %d ready   |"
                     "   RET open  s shelf  p park  r reset  d remove"
                     "  a add  q close")
             group-name (- (length items) parked) parked ready)
     'face 'mode-line)))

(defun resurface--leitner-gv-refresh (group-name)
  "Refresh this group-view buffer's header and table for GROUP-NAME."
  (setq header-line-format (resurface--leitner-gv-build-header group-name))
  (tabulated-list-print t))

(defun resurface--leitner-status-str (item)
  "Short status of ITEM for list views."
  (cond ((resurface--leitner-item-parked-p item)
         (propertize "Parked" 'face 'shadow))
        ((resurface--item-eligible-p item)
         (propertize "Ready" 'face 'warning))
        (t (format "%s %dd"
                   (if (resurface--item-snoozed-p item) "Snoozed" "In")
                   (ceiling (resurface--item-days-until-eligible item))))))

(defun resurface--leitner-gv-entries (group-name)
  "Tabulated-list entries for GROUP-NAME in group view."
  (mapcar
   (lambda (item)
     (list (resurface--item-key item)
           (vector (resurface--item-label item)
                   (resurface--get item :shelf)
                   (resurface--format-ts (resurface--get item :last-seen))
                   (resurface--leitner-staleness-str item)
                   (resurface--leitner-status-str item))))
   (resurface--leitner-group-items group-name)))

;;;###autoload
(defun resurface-leitner-view-group (group-name)
  "Open the detail view listing all files in GROUP-NAME."
  (interactive
   (list (completing-read "View group: " (resurface--leitner-group-names) nil t)))
  (resurface--ensure-data)
  (let ((buf (get-buffer-create (format "*Resurface: Leitner: %s*" group-name))))
    (with-current-buffer buf
      (resurface-leitner-group-view-mode)
      (setq resurface--leitner-gv-group      group-name
            header-line-format     (resurface--leitner-gv-build-header group-name)
            tabulated-list-entries
            (lambda ()
              (resurface--leitner-gv-entries resurface--leitner-gv-group)))
      (setq-local revert-buffer-function
                  (lambda (_a _n)
                    (setq tabulated-list-format (resurface--leitner-gv-column-format))
                    (tabulated-list-init-header)
                    (resurface--leitner-gv-refresh resurface--leitner-gv-group)))
      (tabulated-list-print t))
    (switch-to-buffer buf)))

(defun resurface--open-key (gname key)
  "Open the item with KEY in group GNAME."
  (let* ((item (resurface--leitner-find-item gname key))
         (heading (and item (resurface--heading-p item)
                       (file-exists-p (car key))
                       (resurface--locate-heading gname item))))
    (find-file (car key))
    (when heading (resurface--reveal-heading heading))))

(defun resurface-leitner-gv-open-file ()
  "Open the item on the current detail-view line."
  (interactive)
  (let ((id (tabulated-list-get-id)))
    (when id (resurface--open-key resurface--leitner-gv-group id))))

(defun resurface-leitner-gv-remove-file ()
  "Remove the item on the current line from its group."
  (interactive)
  (let* ((id (tabulated-list-get-id))
         (gname resurface--leitner-gv-group)
         (item (and id (resurface--leitner-find-item gname id))))
    (when (and item
               (yes-or-no-p (format "Remove '%s'? "
                                    (resurface--item-name item))))
      ;; keep auto-sync from bringing it straight back
      (when (resurface--heading-p item)
        (resurface--ignore-heading gname (car id) (list (cdr id))))
      (resurface--remove-item gname id)
      (resurface--persist)
      (resurface--leitner-gv-refresh gname)
      (resurface--leitner-maybe-refresh-dashboard)
      (message "Leitner: removed '%s'." (resurface--item-name item)))))

(defun resurface--leitner-gv-update (fn)
  "Replace the item on this line with the result of calling FN on it."
  (let* ((id (tabulated-list-get-id))
         (gname resurface--leitner-gv-group)
         (item (and id (resurface--leitner-find-item gname id))))
    (unless item (user-error "Leitner: no item on current line"))
    (resurface--leitner-replace-item gname id (funcall fn item))
    (resurface--persist)
    (resurface--leitner-gv-refresh gname)
    (resurface--leitner-maybe-refresh-dashboard)))

(defun resurface-leitner-gv-reset-file ()
  "Make the item on this line never-seen and active, keeping its shelf."
  (interactive)
  (when (yes-or-no-p "Reset this item to never seen? ")
    (resurface--leitner-gv-update
     (lambda (item) (resurface--leitner-item-rate item 'reset)))))

(defun resurface-leitner-gv-set-shelf ()
  "Move the item on this line to another shelf."
  (interactive)
  (resurface--leitner-gv-update
   (lambda (item)
     (resurface--build-item
      item :shelf (completing-read "Shelf: " (resurface--shelf-names)
                                   nil t)))))

(defun resurface-leitner-gv-toggle-park ()
  "Park or unpark the item on this line."
  (interactive)
  (resurface--leitner-gv-update
   (lambda (item)
     (resurface--leitner-item-rate
      item (if (resurface--leitner-item-parked-p item) 'unpark 'park)))))

(defun resurface-leitner-gv-add-headings ()
  "Add Org headings to the group shown in this detail view."
  (interactive)
  (resurface-add-org-headings resurface--leitner-gv-group))

(defun resurface-leitner-gv-add-file ()
  "Add a file to the group shown in this detail view."
  (interactive)
  (resurface-leitner-add-file nil resurface--leitner-gv-group)
  (resurface--leitner-gv-refresh resurface--leitner-gv-group))


;; ===========================================================================
;;  Parked Browser
;;
;; Lists every parked item so any of them can be sent back into rotation.
;; Unparking keeps the last-seen date.

(resurface--define-retirement-browser
 :mode                 resurface-leitner-parked-mode
 :mode-map             resurface-leitner-parked-mode-map
 :mode-lighter         "Resurface-Parked"
 :filter-var           resurface--leitner-parked-group
 :browser-command      resurface-leitner-review-parked
 :bring-back-command   resurface-leitner-parked-unpark
 :help-command         resurface-leitner-parked-help
 :help-prefix          "Leitner parked"
 :row-open-command     resurface-leitner-parked-open-file
 :row-open-fn          #'resurface--open-key
 :buffer-title-fn      (lambda (name)
                         (if name (format "*Resurface: Parked (%s)*" name)
                           "*Resurface: Parked*"))
 :collection-label     "Group"
 :item-label           "Item"
 :state-label          "Last Seen"
 :noun                 "item"
 :state-verb           "parked"
 :pairs-fn             #'resurface--leitner-parked-pairs
 :collection-names-fn  #'resurface--leitner-group-names
 :collection-name-fn   #'identity
 :item-display-fn      #'resurface--item-label
 :item-key-fn          #'resurface--item-key
 :timestamp-fn         (lambda (item) (resurface--get item :last-seen))
 :find-item-fn         #'resurface--leitner-find-item
 :replace-item-fn      #'resurface--leitner-replace-item
 :bring-back-fn        (lambda (item)
                         (resurface--leitner-item-rate item 'unpark))
 :success-message-fn   (lambda (item)
                         (format "Leitner: '%s' is back in rotation."
                                 (resurface--item-name item)))
 :refresh-dashboard-fn #'resurface--leitner-maybe-refresh-dashboard)

(define-obsolete-function-alias 'resurface-leitner-review-graduated
  #'resurface-leitner-review-parked "0.4.0")


;; ===========================================================================
;;  Evil-mode Compatibility
;;
;; Keys `g', `?', `s', `a', `d', `A', `S' are intercepted by evil by default;
;; `evil-set-initial-state' MODE 'emacs tells evil to leave each buffer alone
;; so our own keymaps are consulted.  Tabulated-list navigation (TAB, arrows,
;; n/p) still works since those live in `tabulated-list-mode-map'.  We then
;; add back `j'/`k' as plain evil motion on top.
;;
;; `resurface--evil-tabulated-compat' is the shared helper for this.

(defun resurface--evil-tabulated-compat (major-modes maps)
  "Make evil defer to our own bindings in MAJOR-MODES and MAPS.
MAJOR-MODES (single-letter-command tabulated-list buffers) get their
initial evil state set to `emacs', MAPS (their keymaps) get `j'/`k'
added back on top so line motion still feels like evil."
  (dolist (mode major-modes)
    (evil-set-initial-state mode 'emacs))
  (dolist (map maps)
    (define-key map (kbd "j") #'evil-next-line)
    (define-key map (kbd "k") #'evil-previous-line)))

(with-eval-after-load 'evil
  (resurface--evil-tabulated-compat
   '(resurface-leitner-menu-mode
     resurface-leitner-group-view-mode
     resurface-leitner-parked-mode)
   (list resurface-leitner-menu-mode-map
         resurface-leitner-group-view-mode-map
         resurface-leitner-parked-mode-map))
  (evil-set-initial-state 'resurface-leitner-front-mode 'emacs)  ; SPC/s also live in evil-motion-state-map
  (evil-make-overriding-map resurface-leitner-review-minor-mode-map 'normal)
  (add-hook 'resurface-leitner-review-minor-mode-hook #'evil-normalize-keymaps))


(provide 'resurface)
;;; resurface.el ends here
