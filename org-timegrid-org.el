;;; org-timegrid-org.el --- Org backend for org-timegrid -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Umar Ahmad

;; Author: Umar Ahmad <Gleek@users.noreply.github.com>
;; Assisted-by: Codex:gpt-5.6-sol
;; Maintainer: Umar Ahmad <Gleek@users.noreply.github.com>
;; Version: 0.1.2
;; Keywords: calendar, outlines, convenience
;; URL: https://github.com/Gleek/org-timegrid

;; This file is not part of GNU Emacs.

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Read timed events from live Org buffers and write edits back to them, as an
;; implementation of the org-timegrid backend protocol.  Timestamps that carry
;; a clock time are included, whether plain or after SCHEDULED or DEADLINE;
;; repeaters are expanded into concrete occurrences here, so the renderer never
;; sees repeater syntax.  Edits leave their buffers unsaved by default;
;; `org-timegrid-org-auto-save' enables immediate saving.

;;; Code:

(require 'org)
(require 'org-element)
(require 'org-agenda)
(require 'org-clock)
(require 'org-datetree)
(require 'org-timegrid-model)

(autoload 'org-timegrid-diary--managed-p "org-timegrid-diary")
(autoload 'org-timegrid-diary--edit "org-timegrid-diary")
(autoload 'org-timegrid-diary--delete "org-timegrid-diary")
(autoload 'org-timegrid-diary--previous-deletion "org-timegrid-diary")
(when (and (not (fboundp 'diary-rrule)) (locate-library "diary-icalendar"))
  (autoload 'diary-rrule "diary-icalendar"))
;; The backend value names renderer functions, so the renderer has to be
;; loaded, not autoloaded.  There is no cycle: `org-timegrid.el' never
;; requires Org.
(require 'org-timegrid)
(require 'org-timegrid-calendar)

(defvar org-time-was-given)
(defvar org-end-time-was-given)

(defgroup org-timegrid-org nil
  "Org data support for `org-timegrid'."
  :group 'org-timegrid
  :prefix "org-timegrid-org-")

(defcustom org-timegrid-org-files 'agenda
  "Files queried for Org timestamps and clock records.
The symbol `agenda' means use the variable `org-agenda-files'.  A
function value is called without arguments.  A list is used literally.
The capture file is always queried in addition to these files."
  :type '(choice (const :tag "Org agenda files" agenda)
                 (function :tag "File-producing function")
                 (repeat :tag "Explicit files" file)))

(defcustom org-timegrid-org-capture-file
  (expand-file-name "calendar.org" user-emacs-directory)
  "File reserved for calendar-created Org entries.
The date query always includes this file, even when it is not in the variable
`org-agenda-files'.  New entries are inserted into its live buffer.
They remain unsaved unless `org-timegrid-org-auto-save' is non-nil."
  :type 'file)

(defcustom org-timegrid-org-capture-template
  '(:target file :template "* %{title}\n%{time-range}\n%?")
  "Template used for new calendar entries in the capture file.

TARGET controls the insertion position inside the file.  It may be
`file', `datetree', `(headline NAME)', or `(olp NAME ...)'.  Headings in
the template are relative to that target.

TEMPLATE recognizes `%{title}', `%{time-range}', `%{start}', `%{end}',
`%{duration}', `%<FORMAT>' (formatted from the selected start), and `%?'
for the final point."
  :type '(plist :key-type symbol :value-type sexp))

(defvar org-timegrid-org-show-repeaters t
  "Whether repeating Org timestamps appear on the calendar.
When nil, omit both the anchor and generated occurrences of timestamps
with an Org repeater.")

(defvar org-timegrid-org-show-diary t
  "Whether diary expressions appear on the calendar.")

(defcustom org-timegrid-org-show-clocks t
  "Whether Org CLOCK records appear as calendar blocks."
  :type 'boolean)

(defvar org-timegrid-org-repeater-history t
  "Interpret a heading's timestamps as successive schedule versions.
Override with TIMEGRID_REPEATER_HISTORY (t or nil), as an inherited heading
property or a file #+PROPERTY.  Plain timestamps end previous repeaters.
This convention applies only to Timegrid, not Org Agenda.")

(defun org-timegrid-org--repeater-history-p ()
  "Return the repeater history setting at the current heading."
  (let ((value (org-entry-get nil "TIMEGRID_REPEATER_HISTORY" 'inherit t)))
    (if value (equal (downcase value) "t")
      org-timegrid-org-repeater-history)))

(defun org-timegrid-org--history-boundary (start unit)
  "Return the cutoff at START for a repeater of UNIT."
  (if (eq unit 'hour) start (* 1440 (floor start 1440))))

(defun org-timegrid-org--history-events (events)
  "Annotate EVENTS with schedule cutoffs and edit preparation."
  (when (cl-some (lambda (event)
                   (plist-get (org-timegrid-event-metadata event) :repeater-type))
                 events)
    (let ((ordered (sort (copy-sequence events)
                         (lambda (a b)
                           (let ((start-a (org-timegrid-event-start a))
                                 (start-b (org-timegrid-event-start b)))
                             (if (= start-a start-b)
                                 (and (plist-get (org-timegrid-event-metadata a) :repeater-type)
                                      (not (plist-get (org-timegrid-event-metadata b) :repeater-type)))
                               (< start-a start-b)))))))
      (cl-loop for tail on ordered
               for event = (car tail)
               for next = (cadr tail)
               for metadata = (org-timegrid-event-metadata event)
               for cutoff = (and next (org-timegrid-event-start next))
               do (setf (plist-get metadata :history) t
                        (plist-get metadata :prepare-edit)
                        #'org-timegrid-org--prepare-history-edit
                        (plist-get metadata :history-until)
                        (and cutoff (plist-get metadata :repeater-type)
                             (org-timegrid-org--history-boundary
                              cutoff (plist-get metadata :repeater-unit)))
                        (org-timegrid-event-metadata event) metadata))))
  events)

(defun org-timegrid-org--prepare-history-edit (event &optional deleting)
  "Return EVENT's scope, prompting once per editing session.
DELETING selects the deletion prompt."
  (let ((marker (plist-get (org-timegrid-event-source event) :marker)))
    (unless (and (not deleting)
                 (equal marker (plist-get org-timegrid--edit-context :marker))
                 (equal (org-timegrid-event-start event)
                        (plist-get org-timegrid--edit-context :start)))
      (let* ((choices '(("just this" . this) ("this and future" . future)
                        ("all" . all)))
             (scope (if (plist-get (org-timegrid-event-metadata event) :repeater-type)
                        (cdr (assoc (completing-read
                                     (if deleting "Delete repeating block: "
                                       "Change repeating block: ")
                                     choices nil t nil nil "this and future")
                                    choices))
                      'direct)))
        (setq org-timegrid--edit-context
              (list :marker (copy-marker marker)
                    :start (org-timegrid-event-start event) :scope scope))))
    (plist-get org-timegrid--edit-context :scope)))

(defcustom org-timegrid-org-show-done t
  "Whether timestamps belonging to done Org headings appear."
  :type 'boolean)

(defcustom org-timegrid-org-exclude-tags nil
  "Org tags whose headings should not appear on the calendar.
A heading is excluded when it has any tag in this list, including inherited
tags according to Org's tag inheritance settings."
  :type '(repeat string))

(defvar org-timegrid-org-filter-function
  #'org-timegrid-org-default-filter
  "Function deciding whether an eligible Org timestamp appears.
The function receives the headline and timestamp `org-element' objects and
returns non-nil to keep the timestamp.  Eligible entries are active dates,
diary entries (including `diary-sexp' elements), and, when
`org-timegrid-org-show-clocks' is non-nil, CLOCK record values.
The default function observes all Org filtering options in this group.")

(defun org-timegrid-org--tags (headline)
  "Return HEADLINE's Org tags, resolving inheritance once per parsed heading."
  (let ((cached (org-element-property :org-timegrid-tags headline)))
    (unless cached
      ;; The wrapper also caches headings without tags.
      (setq cached (cons t (save-excursion
                             (goto-char (org-element-property :begin headline))
                             (org-get-tags))))
      (org-element-put-property headline :org-timegrid-tags cached))
    (cdr cached)))

(defun org-timegrid-org-default-filter (headline timestamp)
  "Return non-nil when HEADLINE's TIMESTAMP passes the standard filters."
  (let ((todo (org-element-property :todo-keyword headline)))
    (and (or org-timegrid-org-show-done
             (not (member todo org-done-keywords)))
         (or org-timegrid-org-show-repeaters
             (not (org-element-property :repeater-type timestamp)))
         (or (null org-timegrid-org-exclude-tags)
             (not (seq-intersection org-timegrid-org-exclude-tags
                                    (org-timegrid-org--tags headline)))))))

(defcustom org-timegrid-org-auto-save nil
  "Whether calendar edits immediately save their affected Org files.
When non-nil, creating, moving, resizing, renaming, copying, deleting,
undoing, and redoing a calendar entry save the source buffer after the
edit succeeds."
  :type 'boolean)

(defcustom org-timegrid-org-tag-color-alist nil
  "Map Org tag strings to calendar colours.
A value is a name in `org-timegrid-colors' or any colour string.  Tags
are checked in Org order: file tags, ancestor tags, then local tags,
according to Org's tag inheritance settings.  The last mapped tag wins.
An unmapped heading uses
`org-timegrid-default-color'; colour means something on a calendar, so
inventing one per tag would be noise."
  :type '(alist :key-type (string :tag "Org tag")
                :value-type (choice (symbol :tag "Colour name")
                                    (color :tag "Colour"))))

(defvar org-timegrid-org-color-function
  #'org-timegrid-org-tag-color
  "Function returning the colour for an Org heading, or nil for the default.
It receives the `org-element' headline, so it can colour by TODO state,
priority, property, or file as easily as by tag.")

(defun org-timegrid-org-tag-color (headline)
  "Return the colour mapped to HEADLINE's last mapped Org tag, or nil."
  (let (color)
    (dolist (tag (org-timegrid-org--tags headline) color)
      (setq color (or (cdr (assoc tag org-timegrid-org-tag-color-alist))
                      color)))))

(defun org-timegrid-org--files ()
  "Return the existing, deduplicated Org files to query."
  (let ((files
         (append
          (cond ((eq org-timegrid-org-files 'agenda)
                 (org-agenda-files))
                ((functionp org-timegrid-org-files)
                 (funcall org-timegrid-org-files))
                ((listp org-timegrid-org-files)
                 org-timegrid-org-files)
                (t nil))
          (and org-timegrid-org-capture-file
               (list org-timegrid-org-capture-file)))))
    (delete-dups
     (cl-loop for file in files
              for expanded = (expand-file-name file)
              when (or (file-readable-p expanded)
                       (find-buffer-visiting expanded))
              collect expanded))))

(defun org-timegrid-org-save ()
  "Save modified buffers supplying the grid, including the capture file.
Only save files already visited in Emacs, without asking for confirmation."
  (interactive)
  (dolist (file (org-timegrid-org--files))
    (when-let* ((buffer (find-buffer-visiting file)))
      (with-current-buffer buffer
        (when (buffer-modified-p)
          (save-buffer)))))
  (message "Saved timegrid source buffers"))

(defun org-timegrid-org--format-date (absolute-day)
  "Format ABSOLUTE-DAY for an Org timestamp."
  (let* ((date (calendar-gregorian-from-absolute absolute-day))
         (month (nth 0 date))
         (day (nth 1 date))
         (year (nth 2 date)))
    (format "%04d-%02d-%02d %s" year month day
            (calendar-day-name date t))))

(defun org-timegrid-org--format-clock (minute-of-day)
  "Format MINUTE-OF-DAY as a 24-hour Org clock value."
  (format "%02d:%02d" (/ minute-of-day 60) (% minute-of-day 60)))

(defun org-timegrid-org--format-range (start end)
  "Format absolute minute START and END as an active Org range."
  (let* ((start-day (floor start 1440))
         (end-day (floor end 1440))
         (start-clock (% start 1440))
         (end-clock (% end 1440))
         (start-date (org-timegrid-org--format-date start-day))
         (end-date (org-timegrid-org--format-date end-day)))
    (if (= start-day end-day)
        (format "<%s %s-%s>" start-date
                (org-timegrid-org--format-clock start-clock)
                (org-timegrid-org--format-clock end-clock))
      (format "<%s %s>--<%s %s>" start-date
              (org-timegrid-org--format-clock start-clock)
              end-date
              (org-timegrid-org--format-clock end-clock)))))

(defun org-timegrid-org--format-all-day-range (start end)
  "Format half-open absolute minute START and END as an active Org date range."
  (let* ((start-day (floor start 1440))
         (end-day (floor (1- end) 1440))
         (start-date (org-timegrid-org--format-date start-day)))
    (if (= start-day end-day)
        (format "<%s>" start-date)
      (format "<%s>--<%s>" start-date
              (org-timegrid-org--format-date end-day)))))

(defun org-timegrid-org--all-day-range-p (start end)
  "Return non-nil when START and END describe whole exclusive days."
  (and (= (% start 1440) 0)
       (= (% end 1440) 0)
       (>= (- end start) 1440)))

(defun org-timegrid-org--duplicate-entry-string
    (source title start end &optional all-day clock)
  "Return a top-level copy of SOURCE using TITLE and range START through END.
When ALL-DAY is non-nil, write the range without times.
When CLOCK is non-nil, insert a finished clock instead of a planned range."
  (let* ((source-data (org-timegrid-event-source source))
         (marker (plist-get source-data :marker))
         subtree)
    (unless (and (markerp marker) (marker-buffer marker))
      (user-error "The source entry is no longer live"))
    (with-current-buffer (marker-buffer marker)
      (org-with-wide-buffer
       (goto-char marker)
       (org-back-to-heading t)
       (let ((begin (point)))
         (org-end-of-subtree t t)
         (setq subtree (buffer-substring-no-properties begin (point))))))
    (with-temp-buffer
      (org-mode)
      (insert subtree)
      (goto-char (point-min))
      (org-edit-headline title)
      (while (> (or (org-current-level) 1) 1)
        (org-promote-subtree))
      ;; A duplicate gets a fresh range and no identity properties.
      (goto-char (point-min))
      (while (re-search-forward
              "^[ \t]*:\\(?:ID\\|CUSTOM_ID\\):.*\\(?:\n\\|\\'\\)" nil t)
        (replace-match ""))
      (let (ranges)
        (org-element-map (org-element-parse-buffer) '(timestamp clock diary-sexp)
          (lambda (timestamp)
            (push (cons (org-element-property :begin timestamp)
                        (org-element-property :end timestamp))
                  ranges)))
        (dolist (range (sort ranges (lambda (left right)
                                      (> (car left) (car right)))))
          (delete-region (car range) (cdr range))))
      (goto-char (point-min))
      (while (re-search-forward
              "^[ \t]*\\(?:SCHEDULED:\\|DEADLINE:\\|CLOSED:\\|[ \t]\\)+$"
              nil t)
        (replace-match ""))
      ;; Removing the timestamps and planning values leaves their lines
      ;; empty, so drop the blank run between the heading and the body.
      (goto-char (point-min))
      (forward-line 1)
      (while (and (not (eobp)) (looking-at-p "[ \t]*$"))
        (delete-region (point) (min (point-max) (line-beginning-position 2))))
      (goto-char (point-max))
      (unless (bolp) (insert "\n"))
      (if clock
          (progn
            (goto-char (point-min))
            (org-timegrid-org--insert-clock start end))
        (insert (if all-day
                    (org-timegrid-org--format-all-day-range start end)
                  (org-timegrid-org--format-range start end))
                "\n"))
      (buffer-string))))

(defvar org-timegrid-org-after-create-hook nil
  "Hook run on a heading the calendar has just created.
Point is on the new heading in its own buffer, inside the change group
that inserted it, so a property set here is part of the entry's single
undo step.  This is where a configuration matches whatever its capture
templates do — stamping a CAPTURED property, filing an ID, adding a
default tag.")

(defun org-timegrid-org--format-instant (absolute-minute)
  "Format ABSOLUTE-MINUTE as an active Org timestamp."
  (format "<%s %s>"
          (org-timegrid-org--format-date (floor absolute-minute 1440))
          (org-timegrid-org--format-clock (% absolute-minute 1440))))

(defun org-timegrid-org--absolute-time (absolute-minute)
  "Return an Emacs time value for local ABSOLUTE-MINUTE."
  (let* ((date (calendar-gregorian-from-absolute
                (floor absolute-minute 1440)))
         (clock (% absolute-minute 1440)))
    (encode-time 0 (% clock 60) (/ clock 60)
                 (nth 1 date) (nth 0 date) (nth 2 date))))

(defun org-timegrid-org--expand-capture-template
    (title start end &optional all-day cursor-token)
  "Expand the calendar template for TITLE and range START through END.
When ALL-DAY is non-nil, timestamp substitutions contain dates without
clock times and END is treated as an exclusive midnight bound.
CURSOR-TOKEN, when provided, replaces template `%?' placeholders."
  (let ((text (plist-get org-timegrid-org-capture-template :template))
        (range (if all-day
                   (org-timegrid-org--format-all-day-range start end)
                 (org-timegrid-org--format-range start end)))
        (start-text (if all-day
                        (org-timegrid-org--format-all-day-range
                         start (+ start 1440))
                      (org-timegrid-org--format-instant start)))
        (end-text (if all-day
                      (org-timegrid-org--format-all-day-range
                       (- end 1440) end)
                    (org-timegrid-org--format-instant end))))
    (unless (stringp text)
      (user-error "The timegrid capture template needs a :template string"))
    (let ((replacements
           `(("%{title}" . ,title) ("%{time-range}" . ,range)
             ("%{start}" . ,start-text) ("%{end}" . ,end-text)
             ("%{duration}" . ,(number-to-string (- end start)))
             ("%?" . ,(or cursor-token "%?")))))
      (replace-regexp-in-string
       "%{[^}\n]+}\\|%<[^>\n]+>\\|%\\?"
       (lambda (match)
         (or (cdr (assoc match replacements))
             (if (string-prefix-p "%<" match)
                 (format-time-string (substring match 2 -1)
                                     (org-timegrid-org--absolute-time start))
               match)))
       text t t))))

(defun org-timegrid-org--capture-parent (target start)
  "Move to TARGET for an entry starting at START and return its level."
  (pcase target
    ('file
     (goto-char (point-max))
     0)
    ('datetree
     (org-datetree-find-date-create
      (calendar-gregorian-from-absolute (floor start 1440)))
     (prog1 (org-current-level)
       (org-end-of-subtree t t)))
    (`(headline ,name)
     (goto-char (org-find-olp (list name) t))
     (prog1 (org-current-level)
       (org-end-of-subtree t t)))
    (`(olp . ,path)
     (goto-char (org-find-olp path t))
     (prog1 (org-current-level)
       (org-end-of-subtree t t)))
    (_ (user-error "Unknown timegrid capture target: %S" target))))

(defun org-timegrid-org--relative-template (template parent-level)
  "Make TEMPLATE headings relative to PARENT-LEVEL."
  (if (zerop parent-level)
      template
    (replace-regexp-in-string
     "^\\*+"
     (lambda (stars) (concat (make-string parent-level ?*) stars))
     template)))

(defun org-timegrid-org--insert-capture-template
    (title start end &optional all-day)
  "Insert a new entry for TITLE and range START through END.
When ALL-DAY is non-nil, write the range without times.
Return markers for its beginning and the position selected by `%?'."
  (let* ((target (or (plist-get org-timegrid-org-capture-template :target)
                     'file))
         (cursor-token (make-temp-name "org-timegrid-final-point-"))
         (template (org-timegrid-org--expand-capture-template
                    title start end all-day cursor-token))
         (parent-level (org-timegrid-org--capture-parent target start)))
    (unless (or (= (point-min) (point-max)) (bolp))
      (insert "\n"))
    (let ((beginning (point)))
      (insert (org-timegrid-org--relative-template template parent-level))
      (unless (bolp) (insert "\n"))
      (let ((end (point)))
        (goto-char beginning)
        (if (search-forward cursor-token end t)
            (replace-match "" t t)
          (goto-char beginning)))
      (list (copy-marker beginning) (copy-marker (point))))))

(defvar org-timegrid-org--undo-transactions nil)
(defvar org-timegrid-org--redo-transactions nil)
(defvar org-timegrid-org--transaction-edits nil)
(defvar org-timegrid-org--transaction-deletions nil)
(defvar org-timegrid-org--undo-direction nil
  "Direction of the current undo run: nil for undo and `redo' for redo.")

(defvar-local org-timegrid-org--history-tick nil
  "Source modification tick after the last calendar edit or undo.")


(defmacro org-timegrid-org--with-edit (location &rest body)
  "Run BODY at live buffer or marker LOCATION as one recorded Org edit."
  (declare (indent 1) (debug (form body)))
  (let ((origin (make-symbol "location"))
        (tick (make-symbol "tick")))
    `(let ((,origin ,location))
       (unless (if (markerp ,origin) (marker-buffer ,origin)
                 (buffer-live-p ,origin))
         (user-error "The Org source is no longer live"))
       (with-current-buffer (if (markerp ,origin) (marker-buffer ,origin) ,origin)
         (org-with-wide-buffer
          (when buffer-read-only (user-error "The source Org buffer is read-only"))
          (org-timegrid-org--prepare-history)
          (when (markerp ,origin) (goto-char ,origin))
          (undo-boundary)
          (when (and org-timegrid-org--transaction-edits
                     (not (gethash (current-buffer) org-timegrid-org--transaction-edits)))
            (let ((handle (prepare-change-group)))
              (puthash (current-buffer) (cons handle 0) org-timegrid-org--transaction-edits)
              (activate-change-group handle)))
          (let ((,tick (buffer-chars-modified-tick)))
            (prog1
                (condition-case error-data
                    (atomic-change-group ,@body)
                  ((error quit)
                   (setq org-timegrid-org--history-tick (buffer-chars-modified-tick))
                   (signal (car error-data) (cdr error-data))))
              (unless (= ,tick (buffer-chars-modified-tick))
                (undo-boundary)
                (org-timegrid-org--note-edit)))))))))

(defun org-timegrid-org--format-clock-range (start end)
  "Format START and END as a pair of inactive Org timestamps."
  (mapconcat (lambda (minute)
               (format-time-string (org-time-stamp-format t t)
                                   (org-timegrid-org--absolute-time minute)))
             (list start end) "--"))

(defun org-timegrid-org--insert-clock (start end)
  "Insert a finished clock at the current heading using Org's drawer settings."
  (org-clock-find-position nil)
  (insert org-clock-string " " (org-timegrid-org--format-clock-range start end) "\n")
  (forward-line -1)
  (org-clock-update-time-maybe)
  (forward-line 1))

(defun org-timegrid-org--parse-heading-at-point ()
  "Parse the current Org heading for access to its section and title."
  (save-restriction
    (org-narrow-to-subtree)
    (car (org-element-contents (org-element-parse-buffer)))))

(defun org-timegrid-org--preserve-repeat-after-add (start)
  "Return timestamps preserving the current heading's repeater at START."
  (when (org-timegrid-org--repeater-history-p)
    ;; A hidden repeater can still be cut off by a new timestamp.
    (let ((org-timegrid-org-show-repeaters t))
      (seq-some
       (lambda (event)
         (when-let* ((metadata (org-timegrid-event-metadata event))
                     (unit (plist-get metadata :repeater-unit))
                     ((> (or (plist-get metadata :repeater-value) 0) 0))
                     ((<= (org-timegrid-event-start event) start))
                     (cutoff (org-timegrid-org--history-boundary start unit))
                     (first (car (org-timegrid-org--expand-event event cutoff nil))))
           (let* ((single (= cutoff (org-timegrid-org--history-boundary
                                     (org-timegrid-event-start first) unit)))
                  (resume (and single (org-timegrid-org--next-occurrence first)))
                  (timestamp (org-timegrid-org--timestamp-at-marker
                              (plist-get (org-timegrid-event-source event) :marker))))
             (cons (org-timegrid-org--history-occurrence first timestamp single)
                   (when resume
                     (list (org-timegrid-org--history-occurrence resume timestamp)))))))
       (org-timegrid-org--headline-schedule
        (or buffer-file-name (buffer-name))
        (org-timegrid-org--parse-heading-at-point) t)))))

(defun org-timegrid-org--add-range (record start end &optional all-day clock)
  "Add START through END to the heading identified by RECORD.
RECORD is a heading marker or an event source retained while cutting.
CLOCK inserts a finished clock using Org's drawer settings.
Return the source position for a non-clock timestamp."
  (org-timegrid-org--with-edit (if (markerp record) record
                                 (plist-get record :marker))
    (org-back-to-heading t)
    (if clock
        (org-timegrid-org--insert-clock start end)
      (let ((preserved (save-excursion
                         (org-timegrid-org--preserve-repeat-after-add start))))
        (org-end-of-meta-data t)
        (unless (bolp) (insert "\n"))
        (prog1 (point)
          (insert (if all-day
                      (org-timegrid-org--format-all-day-range start end)
                    (org-timegrid-org--format-range start end))
                  "\n")
          (dolist (timestamp preserved)
            (insert timestamp "\n")))))))

(defun org-timegrid-org--create-event
    (title start end &optional source target time-kind)
  "Create TITLE from absolute minute START to END in the capture buffer.
When SOURCE is non-nil, duplicate that event.  When TARGET is non-nil,
add the range to that existing heading instead.  TIME-KIND explicitly
distinguishes date-only values from midnight-aligned timed values."
  (when source (org-timegrid-org--check-edit source))
  (let* ((clock (or (and source (plist-get (org-timegrid-event-metadata source) :clock))
                   (and (listp target) (eq (plist-get target :kind) 'clock))))
         (all-day (if time-kind
                      (eq time-kind 'all-day)
                    (and (not clock) (org-timegrid-org--all-day-range-p start end)))))
    (when (and clock (or all-day (<= end start)))
      (user-error "Clocks need a positive timed range"))
    (when (and all-day (not (org-timegrid-org--all-day-range-p start end)))
      (user-error "All-day ranges must span whole days"))
    (if target
        (progn
          (org-timegrid-org--add-range target start end all-day clock)
          (message "Added time block to %s" title))
      (let ((file org-timegrid-org-capture-file)
            (entry (and source
                        (org-timegrid-org--duplicate-entry-string
                         source title start end all-day clock))))
        (unless file
          (user-error "Set `org-timegrid-org-capture-file' first"))
        (let ((buffer (find-file-noselect (expand-file-name file))))
          (with-current-buffer buffer
            (unless (derived-mode-p 'org-mode)
              (org-mode))
            (org-timegrid-org--with-edit buffer
              (goto-char (point-max))
              (let* ((positions
                      (if entry
                          (progn
                            (unless (or (= (point-min) (point-max)) (bolp))
                              (insert "\n"))
                            (unless (or (= (point-min) (point-max))
                                        (save-excursion
                                          (forward-line -1)
                                          (looking-at-p "[[:space:]]*$")))
                              (insert "\n"))
                            (let ((beginning (copy-marker (point))))
                              (insert entry)
                              (list beginning beginning)))
                        (org-timegrid-org--insert-capture-template
                         title start end all-day)))
                     (beginning (car positions))
                     (final-point (cadr positions)))
                ;; Run the hook inside the change group, with point on the new
                ;; heading, so anything it adds belongs to the same undo step as
                ;; the entry rather than needing a second undo of its own.
                (goto-char beginning)
                (run-hooks 'org-timegrid-org-after-create-hook)
                (goto-char final-point)))
            (message "Added %s" title)))))))

(defun org-timegrid-org--headline-content (headline)
  "Return HEADLINE's title and own section, excluding child headings."
  (append (org-element-property :title headline)
          (seq-filter (lambda (element)
                        (eq (org-element-type element) 'section))
                      (org-element-contents headline))))

(defun org-timegrid-org--headline-has-active-timestamp-p (headline)
  "Return non-nil when HEADLINE's title or own section has an active timestamp."
  (org-element-map (org-timegrid-org--headline-content headline) 'timestamp
    (lambda (timestamp)
      (memq (org-element-property :type timestamp) '(active active-range)))
    nil t))

(defun org-timegrid-org--heading-last-duration (headline)
  "Return HEADLINE's latest explicitly recorded timed block duration.
Only timestamps in the heading's title and own section count."
  (let ((content (org-timegrid-org--headline-content headline))
        latest start)
    (org-element-map content 'timestamp
      (lambda (timestamp)
        (when (and (org-timegrid-org--timestamp-timed-p timestamp)
                   (org-timegrid-org--timestamp-range-p timestamp)
                   (integerp (org-element-property :hour-end timestamp)))
          (let ((time (org-timegrid-org--timestamp-minutes timestamp nil)))
            (when (or (null start) (> time start))
              (setq latest timestamp start time))))))
    (when latest
      (- (org-timegrid-org--timestamp-minutes latest t) start))))

(defvar org-timegrid-org-entry-filter-function
  #'org-timegrid-org-default-entry-filter
  "Function deciding which headings are offered when creating a block.
Called with the headline's `org-element' object in its source buffer,
with point at the heading.  Return non-nil to include it.  The function
can inspect tags, properties, or `buffer-file-name'.  Set to `always' to
offer every heading in `org-timegrid-org-files' and the capture file.
The default includes unfinished TODO headings and plain headings with
an active timestamp in their title or own section.")

(defun org-timegrid-org-default-entry-filter (headline)
  "Return non-nil when HEADLINE is unfinished and has a TODO or active date."
  (and (not (eq (org-element-property :todo-type headline) 'done))
       (or (org-element-property :todo-keyword headline)
           (org-timegrid-org--headline-has-active-timestamp-p headline))))

(defun org-timegrid-org--heading-candidates ()
  "Return headings accepted by `org-timegrid-org-entry-filter-function'."
  (let ((counts (make-hash-table :test #'equal))
        candidates)
    (dolist (file (org-timegrid-org--files))
      (with-current-buffer (find-file-noselect file)
        (org-with-wide-buffer
         (org-element-map (org-element-parse-buffer) 'headline
           (lambda (headline)
             (when (save-excursion
                     (goto-char (org-element-property :begin headline))
                     (funcall org-timegrid-org-entry-filter-function headline))
               (let* ((title (org-element-property :raw-value headline))
                      (todo (org-element-property :todo-keyword headline))
                      (marker (copy-marker
                               (org-element-property :begin headline)))
                      (tags (save-excursion
                              (goto-char marker)
                              (org-get-tags)))
                      (duration (org-timegrid-org--heading-last-duration headline))
                      (path (save-excursion
                              (goto-char marker)
                              (org-get-outline-path)))
                      (context (string-join
                                (append path
                                        (list (file-name-nondirectory file)))
                                " / "))
                      (tag-text (and tags
                                     (concat ":" (string-join tags ":") ":")))
                      (display
                        (string-join
                         (delq nil
                              (list (and todo
                                         (propertize
                                          todo 'face
                                          (org-get-todo-face todo)))
                                    title))
                        "  "))
                      (columns
                       (list (propertize (if duration (format "last: %dm" duration) "")
                                         'face 'font-lock-doc-face)
                             (propertize (or tag-text "") 'face 'org-tag)
                             (propertize context 'face 'font-lock-doc-face))))
                 (put-text-property 0 (length display)
                                    'org-timegrid-columns columns display)
                 (puthash display (1+ (gethash display counts 0)) counts)
                 (push (cons display (cons title marker)) candidates))))
           nil nil 'section))))
    ;; Keep identical titles selectable without adding context to every title.
    (mapcar (lambda (entry)
              (if (= (gethash (car entry) counts) 1)
                  entry
                (cons (concat (car entry) "  ["
                              (nth 2 (get-text-property
                                      0 'org-timegrid-columns (car entry))) "]")
                      (cdr entry))))
            (nreverse candidates))))

(defun org-timegrid-org--affix-entries (entries columns-by-entry)
  "Align annotations for completion ENTRIES using COLUMNS-BY-ENTRY."
  (let* ((rows (mapcar
                (lambda (entry)
                  (cons entry (gethash entry columns-by-entry)))
                entries))
         (widths (mapcar (lambda (column)
                           (apply #'max 0
                                  (mapcar (lambda (row)
                                            (string-width (nth column row)))
                                          rows)))
                         '(0 1 2))))
    (mapcar
     (lambda (row)
       (list (car row) ""
             (mapconcat (lambda (column)
                          (concat (make-string
                                   (+ 2 (- (nth column widths)
                                           (string-width (nth column row))))
                                   ?\s)
                                  (nth (1+ column) row)))
                        '(0 1 2) "")))
     rows)))

(defun org-timegrid-org-read-entry (&optional multiple)
  "Read an eligible Org heading, or a title for a new capture entry.
With MULTIPLE, return a list of entries using `completing-read-multiple'."
  (let* ((candidates (org-timegrid-org--heading-candidates))
         columns-by-entry
         (affix (lambda (entries)
                  (unless columns-by-entry
                    (setq columns-by-entry (make-hash-table :test #'equal))
                    ;; Keep the same first match as the completion alist.
                    (dolist (candidate candidates)
                      (let ((name (car candidate)))
                        (unless (gethash name columns-by-entry)
                          (puthash name (get-text-property 0 'org-timegrid-columns name)
                                   columns-by-entry)))))
                  (org-timegrid-org--affix-entries entries columns-by-entry)))
         (table (lambda (string predicate action)
                  (if (eq action 'metadata)
                      `(metadata (category . org-timegrid-entry)
                                 (affixation-function . ,affix))
                    (complete-with-action action candidates string predicate))))
         (choices (if multiple
                      (completing-read-multiple "Tasks: " table nil nil)
                    (list (completing-read "Task: " table nil nil))))
         (entries (mapcar (lambda (choice)
                            (or (cdr (assoc choice candidates)) (cons choice nil)))
                          choices)))
    (if multiple entries (car entries))))


(defun org-timegrid-org--prepare-history ()
  "Drop transactions invalidated by intervening edits to this source buffer."
  (unless (equal org-timegrid-org--history-tick (buffer-chars-modified-tick))
    (dolist (stack '(org-timegrid-org--undo-transactions
                     org-timegrid-org--redo-transactions))
      (set stack (seq-remove (lambda (transaction)
                               (assq (current-buffer) transaction))
                             (symbol-value stack))))))

(defun org-timegrid-org--save-buffer ()
  "Save the current Org buffer when calendar auto-save is enabled."
  (when (and org-timegrid-org-auto-save buffer-file-name (buffer-modified-p))
    (save-buffer)))

(defun org-timegrid-org--note-edit ()
  "Record one calendar edit in the current source buffer.
Save immediately outside a transaction; transactions save once at commit."
  (if org-timegrid-org--transaction-edits
      (cl-incf (cdr (gethash (current-buffer) org-timegrid-org--transaction-edits)))
    (push (list (cons (current-buffer) 1))
          org-timegrid-org--undo-transactions)
    (setq org-timegrid-org--redo-transactions nil
          org-timegrid-org--undo-direction nil))
  (setq org-timegrid-org--history-tick (buffer-chars-modified-tick))
  (unless org-timegrid-org--transaction-edits
    (org-timegrid-org--save-buffer)))

(defun org-timegrid-org--apply-history (transaction redo)
  "Apply TRANSACTION as undo, or as REDO when non-nil.
Check every source before changing any buffer."
  (dolist (edit transaction)
    (unless (buffer-live-p (car edit))
      (user-error "A source buffer needed for undo is no longer live"))
    (with-current-buffer (car edit)
      (when buffer-read-only (user-error "%s is read-only" (buffer-name)))
      (when (eq buffer-undo-list t)
        (user-error "Undo is disabled in %s" (buffer-name)))
      (unless (equal org-timegrid-org--history-tick (buffer-chars-modified-tick))
        (user-error "Org source changed outside the calendar; undo in the source buffer"))))
  (dolist (edit transaction)
    (let ((buffer (car edit)) (count (cdr edit)))
      (with-current-buffer buffer
        ;; A continued run of `undo' calls becomes one redo unit in Emacs.
        (dotimes (index (if redo 1 count))
          (let ((last-command (and (> index 0) (if redo 'undo-redo 'undo)))
                (this-command this-command))
            (if redo (undo-redo) (undo-only))))
        ;; Source buffers do not run their own command loop while the calendar
        ;; drives them.  Establish the boundary that Emacs would normally add
        ;; after an interactive undo command.
        (undo-boundary)
        (setq org-timegrid-org--history-tick (buffer-chars-modified-tick))))))

(defun org-timegrid-org--transaction (function)
  "Run FUNCTION as one atomic backend transaction."
  (if org-timegrid-org--transaction-edits
      (funcall function)
    (let ((org-timegrid-org--transaction-edits (make-hash-table :test #'eq))
          (org-timegrid-org--transaction-deletions (make-hash-table :test #'eq))
          accepted result transaction)
      (unwind-protect
          (setq result (funcall function) accepted t)
        (maphash
         (lambda (buffer edit)
           (when (buffer-live-p buffer)
             (with-current-buffer buffer
               (let ((inhibit-read-only t))
                 (if accepted
                     (progn
                       (undo-amalgamate-change-group (car edit))
                       (accept-change-group (car edit))
                       (when (> (cdr edit) 0) (push (cons buffer 1) transaction)))
                   (cancel-change-group (car edit))))
               (undo-boundary)
               (setq org-timegrid-org--history-tick (buffer-chars-modified-tick)))))
         org-timegrid-org--transaction-edits))
      (when transaction
        (push transaction org-timegrid-org--undo-transactions)
        (setq org-timegrid-org--redo-transactions nil
              org-timegrid-org--undo-direction nil)
        (dolist (edit transaction)
          (with-current-buffer (car edit) (org-timegrid-org--save-buffer))))
      result)))

(defun org-timegrid-org--undo (continue redo)
  "Undo, or REDO, the calendar's most recent Org edit.
CONTINUE means this call extends an unbroken run of them, so the source
buffer keeps walking back through its own undo history instead of
undoing the previous undo.  Each calendar edit is bracketed by
`undo-boundary', so one press is one edit."
  (let* ((direction
          (cond (redo 'redo)
                (continue org-timegrid-org--undo-direction)
                (org-timegrid-org--redo-transactions 'redo)))
         (from (if direction org-timegrid-org--redo-transactions
                 org-timegrid-org--undo-transactions))
         (transaction (car from)))
    (unless transaction
      (user-error "The calendar has no edit to %s"
                  (if direction "redo" "undo")))
    (org-timegrid-org--apply-history transaction direction)
    (setq org-timegrid-org--undo-direction direction)
    (if direction
        (progn
          (setq org-timegrid-org--redo-transactions (cdr from))
          (push transaction org-timegrid-org--undo-transactions))
      (setq org-timegrid-org--undo-transactions (cdr from))
      (push transaction org-timegrid-org--redo-transactions))
    (dolist (edit transaction)
      (with-current-buffer (car edit) (org-timegrid-org--save-buffer)))))

(defun org-timegrid-org--remove-entry (event)
  "Delete the whole Org heading that owned EVENT."
  (unless (and (plist-get (org-timegrid-event-metadata event) :diary)
               (eq (car (org-timegrid-diary--previous-deletion event)) 'all))
    (org-timegrid-org--check-edit event))
  (org-timegrid-org--with-edit (plist-get (org-timegrid-event-source event) :marker)
    (org-back-to-heading t)
    (delete-region (point)
                   (save-excursion (org-end-of-subtree t t) (point))))
  (message "Deleted %s" (org-timegrid-event-title event)))

(defun org-timegrid-org--timestamp-at-marker (marker)
  "Return the Org timestamp element at MARKER, or signal an error."
  (unless (and (markerp marker) (marker-buffer marker))
    (user-error "The source timestamp marker is no longer live"))
  (with-current-buffer (marker-buffer marker)
    (save-restriction
      (widen)
      (goto-char marker)
      (let ((element (or (org-element-timestamp-parser)
                         (org-element-context))))
        (unless (eq (org-element-type element) 'timestamp)
          (user-error "The source timestamp changed; refresh the calendar"))
        element))))

(defun org-timegrid-org--put-endpoint
    (timestamp endpoint absolute-minute)
  "Set TIMESTAMP ENDPOINT from ABSOLUTE-MINUTE.
ENDPOINT is the symbol `start' or `end'."
  (let* ((absolute-day (floor absolute-minute 1440))
         (minute-of-day (% absolute-minute 1440))
         (date (calendar-gregorian-from-absolute absolute-day))
         (suffix (symbol-name endpoint)))
    (org-element-put-property
     timestamp (intern (format ":year-%s" suffix)) (nth 2 date))
    (org-element-put-property
     timestamp (intern (format ":month-%s" suffix)) (nth 0 date))
    (org-element-put-property
     timestamp (intern (format ":day-%s" suffix)) (nth 1 date))
    (org-element-put-property
     timestamp (intern (format ":hour-%s" suffix)) (/ minute-of-day 60))
    (org-element-put-property
     timestamp (intern (format ":minute-%s" suffix)) (% minute-of-day 60))))

(defun org-timegrid-org--put-date-endpoint (timestamp endpoint absolute-day)
  "Set date-only TIMESTAMP ENDPOINT from ABSOLUTE-DAY."
  (let* ((date (calendar-gregorian-from-absolute absolute-day))
         (suffix (symbol-name endpoint)))
    (org-element-put-property
     timestamp (intern (format ":year-%s" suffix)) (nth 2 date))
    (org-element-put-property
     timestamp (intern (format ":month-%s" suffix)) (nth 0 date))
    (org-element-put-property
     timestamp (intern (format ":day-%s" suffix)) (nth 1 date))
    (org-element-put-property
     timestamp (intern (format ":hour-%s" suffix)) nil)
    (org-element-put-property
     timestamp (intern (format ":minute-%s" suffix)) nil)))

(defun org-timegrid-org--rewrite-all-day-timestamp (timestamp start end)
  "Return date-only TIMESTAMP rewritten to half-open START through END.
END is exclusive internally; Org's written date-range endpoint is inclusive."
  (let* ((copy (copy-tree timestamp))
         (start-day (floor start 1440))
         (end-day (floor (1- end) 1440))
         (range (> end-day start-day)))
    (org-element-put-property copy :type (if range 'active-range 'active))
    (org-element-put-property copy :range-type (and range 'daterange))
    (org-timegrid-org--put-date-endpoint copy 'start start-day)
    (org-timegrid-org--put-date-endpoint copy 'end end-day)
    (org-element-interpret-data copy)))

(defun org-timegrid-org--rewrite-timestamp
    (timestamp start end)
  "Return TIMESTAMP rewritten to absolute START and END minutes."
  (let ((copy (copy-tree timestamp)))
    (org-element-put-property copy :type 'active-range)
    (org-element-put-property
     copy :range-type
     (if (= (floor start 1440) (floor end 1440))
         'timerange
       'daterange))
    (org-timegrid-org--put-endpoint copy 'start start)
    (org-timegrid-org--put-endpoint copy 'end end)
    (org-element-interpret-data copy)))

(defun org-timegrid-org--validate-event-source (event timestamp)
  "Ensure TIMESTAMP still matches the source represented by EVENT."
  (when (eq (plist-get (org-timegrid-event-source event) :kind) 'clock)
    (with-current-buffer (marker-buffer (plist-get (org-timegrid-event-source event) :marker))
      (org-with-wide-buffer
       (goto-char (org-element-property :begin timestamp))
       (let ((clock (org-element-context)))
         (unless (and (eq (org-element-type clock) 'clock)
                      (eq (org-element-property :status clock) 'closed))
           (user-error "The clock changed or is running; refresh the calendar"))))))
  (let ((expected (plist-get (org-timegrid-event-metadata event)
                             :raw-value))
        (actual (org-element-property :raw-value timestamp)))
    (unless (equal expected actual)
      (user-error "The source timestamp changed; refresh the calendar"))))

(defun org-timegrid-org--rename-heading (marker title)
  "Rename the Org heading owning MARKER to TITLE."
  (with-current-buffer (marker-buffer marker)
    (org-with-wide-buffer
     (goto-char marker)
     (org-back-to-heading t)
     (org-edit-headline title))))

(defun org-timegrid-org--update-event-range
    (event start end &optional title time-kind)
  "Update EVENT to START through END, optional TITLE, and TIME-KIND."
  (if (and (not title) (org-timegrid-org--managed-diary-p event))
      (org-timegrid-diary--edit event start end time-kind)
    (org-timegrid-org--check-edit event)
    (if (and (plist-get (org-timegrid-event-metadata event) :history)
             (not title))
        (org-timegrid-org--update-history-range event start end time-kind)
      (org-timegrid-org--update-anchor-range event start end title time-kind))))

(defun org-timegrid-org--update-anchor-range
    (event start end &optional title time-kind)
  "Update EVENT's original anchor to START and END.
TITLE and TIME-KIND, when non-nil, replace its title and timestamp kind."
  (let* ((source (org-timegrid-event-source event))
         (marker (plist-get source :marker))
         (clock (eq (plist-get source :kind) 'clock))
         (timestamp (org-timegrid-org--timestamp-at-marker marker)))
    (when (and clock (or (eq time-kind 'all-day) (<= end start)))
      (user-error "Clocks need a positive timed range"))
    (org-timegrid-org--validate-event-source event timestamp)
    (org-timegrid-org--with-edit marker
      (let* ((all-day (org-timegrid-event-all-day event))
             (base-start
              (if all-day
                  (org-timegrid-org--timestamp-all-day-minutes timestamp nil)
                (org-timegrid-org--timestamp-minutes timestamp nil)))
             (occurrence-start (org-timegrid-event-start event))
             (new-base-start (+ base-start (- start occurrence-start)))
             (new-base-end (+ new-base-start (- end start)))
             (new-all-day
              (if time-kind
                  (eq time-kind 'all-day)
                (and all-day
                     (= (% new-base-start 1440) 0)
                     (= (% new-base-end 1440) 0)
                     (>= (- new-base-end new-base-start) 1440))))
             (replacement
              (if (and new-all-day
                       (not (org-timegrid-org--all-day-range-p
                             new-base-start new-base-end)))
                  (user-error "All-day ranges must span whole days")
                (cond
                 (clock (org-timegrid-org--format-clock-range new-base-start new-base-end))
                 (new-all-day
                  (org-timegrid-org--rewrite-all-day-timestamp
                   timestamp new-base-start new-base-end))
                 (t
                  (org-timegrid-org--rewrite-timestamp
                   timestamp new-base-start new-base-end))))))
        (goto-char (org-element-property :begin timestamp))
        (delete-region (org-element-property :begin timestamp)
                       (org-element-property :end timestamp))
        (insert replacement)
        (when clock
          (org-clock-update-time-maybe)
          ;; Org normalizes timestamps with insert-before-markers.
          (set-marker marker (org-element-property :begin timestamp))))
      (when title
        (org-timegrid-org--rename-heading marker title)))
    ;; Keep validation metadata coherent for another optimistic update.
    (let* ((updated (org-timegrid-org--timestamp-at-marker marker))
           (metadata (copy-sequence (org-timegrid-event-metadata event))))
      ;; Retiming a title timestamp changes every block's heading label.
      (when (and (not (equal (plist-get metadata :raw-value)
                             (org-element-property :raw-value updated)))
                 (with-current-buffer (marker-buffer marker)
                   (save-excursion (goto-char marker) (org-at-heading-p))))
        (setq metadata (plist-put metadata :reload-after-edit t)))
      (setf (org-timegrid-event-start event) start
            (org-timegrid-event-end event) end
            (org-timegrid-event-all-day event)
            (if time-kind
                (eq time-kind 'all-day)
              (org-timegrid-org--timestamp-all-day-p updated))
            (plist-get metadata :raw-value)
            (org-element-property :raw-value updated)
            (org-timegrid-event-metadata event) metadata))
    (message "%s %s" (if title "Renamed" "Retimed")
             (org-timegrid-event-title event))))

(defun org-timegrid-org--history-replacement (timestamp start end all-day
                                                        &optional single cancelled)
  "Rewrite TIMESTAMP to START and END, optionally as a SINGLE occurrence.
ALL-DAY selects date-only output; CANCELLED makes the timestamp inactive."
  (let ((copy (copy-tree timestamp)))
    (when single
      (dolist (key '(:repeater-type :repeater-value :repeater-unit))
        (org-element-put-property copy key nil)))
    (let ((text (if all-day
                    (org-timegrid-org--rewrite-all-day-timestamp copy start end)
                  (org-timegrid-org--rewrite-timestamp copy start end))))
      (if cancelled
          (concat "CANCELLED: " (subst-char-in-string
                                ?> ?\] (subst-char-in-string ?< ?\[ text)))
        text))))

(defun org-timegrid-org--history-anchors (event)
  "Read the history of the heading containing EVENT."
  (let* ((source (org-timegrid-event-source event))
         (marker (plist-get source :marker)))
    (org-with-point-at marker
      (org-back-to-heading t)
      (org-timegrid-org--headline-schedule
       (plist-get source :file) (org-timegrid-org--parse-heading-at-point) t))))

(defun org-timegrid-org--history-gap-p (anchors marker earlier later)
  "Check that ANCHORS between EARLIER and LATER leave room to move MARKER.
EARLIER and LATER are midnight boundaries."
  (not
   (seq-some
    (lambda (anchor)
      (let ((base (org-timegrid-event-start anchor))
            (same-source (equal marker
                                (plist-get (org-timegrid-event-source anchor) :marker))))
        (or
         ;; Another anchor could cut off the moved series, even if cancelled.
         (and (not same-source) (<= earlier base (+ later 1439)))
         (when-let* (((and (< base later)
                          (or (not same-source)
                              (plist-get (org-timegrid-event-metadata anchor) :repeater-type))))
                     (occurrence (car (org-timegrid-org--expand-event anchor earlier nil))))
           (< (org-timegrid-event-start occurrence) later)))))
    anchors)))

(defun org-timegrid-org--validate-history-range (event start end all-day scope)
  "Validate the edit and return non-nil if EVENT's old cutoff must stay."
  (when (and (eq (plist-get (org-timegrid-event-metadata event) :repeater-unit) 'hour)
             (not (eq scope 'all)))
    (user-error "Hourly history repeaters currently support only All edits"))
  (when (and all-day (not (org-timegrid-org--all-day-range-p start end)))
    (user-error "All-day ranges must span whole days"))
  (let* ((old-start (org-timegrid-event-start event))
         (old-day (* 1440 (floor old-start 1440)))
         (target-day (* 1440 (floor start 1440))))
    (when (and (not (eq scope 'all)) (/= target-day old-day))
      (unless (or (eq scope 'direct)
                  (and (eq scope 'future) (< target-day old-day)))
        (user-error "Scoped history edits must stay on the occurrence's date"))
      (let* ((anchors (org-timegrid-org--history-anchors event))
             (marker (plist-get (org-timegrid-event-source event) :marker))
             (direct (eq scope 'direct))
             ;; The same start can share an existing one-off cutoff.
             (cutoffs (when direct
                        (seq-filter
                         (lambda (anchor)
                           (let ((metadata (org-timegrid-event-metadata anchor)))
                             (and (plist-get metadata :cancelled)
                                  (not (plist-get metadata :repeater-type))
                                  (member (org-timegrid-event-start anchor)
                                          (list old-start start)))))
                         anchors))))
        (unless (org-timegrid-org--history-gap-p
                 (seq-difference anchors cutoffs #'eq) marker
                 (min target-day old-day) (max target-day old-day))
          (user-error (if direct
                          "Moving this block would change existing history"
                        "Moving this series earlier would change existing history")))
        (and direct
             (not (seq-some (lambda (cutoff) (= old-start (org-timegrid-event-start cutoff)))
                            cutoffs))
             (seq-some
              (lambda (anchor)
                (let* ((metadata (org-timegrid-event-metadata anchor))
                       (cutoff (plist-get metadata :history-until)))
                  (and cutoff
                       (= cutoff (org-timegrid-org--history-boundary
                                  old-start (plist-get metadata :repeater-unit))))))
              anchors))))))

(defun org-timegrid-org--history-occurrence (event timestamp &optional single)
  "Format EVENT's occurrence using TIMESTAMP, dropping recurrence if SINGLE."
  (org-timegrid-org--history-replacement
   timestamp
   (org-timegrid-event-start event) (org-timegrid-event-end event)
   (org-timegrid-event-all-day event) single))

(defun org-timegrid-org--write-history-range
    (event timestamp start end all-day scope deleting)
  "Rewrite TIMESTAMP for EVENT; return its new (MARKER . KIND).
START, END, ALL-DAY, SCOPE and DELETING describe the edit.  The caller owns
buffer selection, validation and the atomic change group."
  (let* ((source (org-timegrid-event-source event))
         (old-start (org-timegrid-event-start event))
         (base (if (org-timegrid-event-all-day event)
                   (org-timegrid-org--timestamp-all-day-minutes timestamp nil)
                 (org-timegrid-org--timestamp-minutes timestamp nil)))
         (replace (or (memq scope '(direct all)) (= base old-start)))
         (offset (if (eq scope 'all) (- base old-start) 0)))
    (when-let* (((eq scope 'this))
                (resume (org-timegrid-org--next-occurrence event)))
      (goto-char (org-element-property :end timestamp))
      (insert "\n" (org-timegrid-org--history-occurrence resume timestamp)))
    (if replace
        (let ((region (if deleting
                          (org-timegrid-org--timestamp-region
                           timestamp (plist-get source :kind))
                        (cons (org-element-property :begin timestamp)
                              (org-element-property :end timestamp)))))
          (goto-char (car region))
          (delete-region (car region) (cdr region)))
      (goto-char (org-element-property :end timestamp))
      (insert "\n"))
    (let ((marker (copy-marker (point))))
      (insert (org-timegrid-org--history-replacement
               timestamp (+ start offset) (+ end offset)
               all-day (eq scope 'this) deleting))
      (when deleting
        (set-marker marker (+ (marker-position marker) (length "CANCELLED: "))))
      (cons marker (if (or deleting (not replace)) 'timestamp
                     (plist-get source :kind))))))

(defun org-timegrid-org--sync-history-event (event location start end all-day scope)
  "Update EVENT and editing context after writing LOCATION with START and END.
ALL-DAY and SCOPE describe the edit; LOCATION is a (MARKER . KIND) pair."
  (let* ((marker (car location))
         (timestamp (org-timegrid-org--timestamp-at-marker marker))
         (source (org-timegrid-event-source event))
         (metadata (org-timegrid-event-metadata event))
         (id (org-timegrid-org--event-id
              (plist-get source :file) (marker-position marker) (cdr location))))
    (dolist (property '(:raw-value :repeater-type :repeater-value :repeater-unit))
      (setq metadata (plist-put metadata property (org-element-property property timestamp))))
    (setf (plist-get source :marker) marker
          (plist-get source :kind) (cdr location)
          (org-timegrid-event-id event) (if (plist-get metadata :repeater-type) (list id start) id)
          (org-timegrid-event-start event) start
          (org-timegrid-event-end event) end
          (org-timegrid-event-all-day event) all-day
          (org-timegrid-event-metadata event) (plist-put metadata :reload-after-edit t))
    (setq org-timegrid--edit-context
          (list :marker (copy-marker marker) :start start
                :scope (if (eq scope 'this) 'direct scope)))))

(defun org-timegrid-org--update-history-range (event start end time-kind &optional deleting scope)
  "Edit EVENT's series to START and END with TIME-KIND, or cancel if DELETING.
SCOPE, when non-nil, supplies the edit scope without prompting."
  (let* ((scope (or scope (org-timegrid-org--prepare-history-edit event deleting)))
         (marker (plist-get (org-timegrid-event-source event) :marker))
         (timestamp (org-timegrid-org--timestamp-at-marker marker))
         (all-day (if time-kind (eq time-kind 'all-day)
                    (org-timegrid-event-all-day event)))
         location cutoff)
    (org-timegrid-org--validate-event-source event timestamp)
    (when (org-timegrid-org--validate-history-range event start end all-day scope)
      (setq cutoff (org-timegrid-org--history-replacement
                    timestamp (org-timegrid-event-start event)
                    (org-timegrid-event-end event) (org-timegrid-event-all-day event)
                    t t)))
    (org-timegrid-org--with-edit marker
      (setq location (org-timegrid-org--write-history-range
                      event timestamp start end all-day scope deleting))
      (when cutoff
        (let ((moved (car location)))
          (set-marker-insertion-type moved t)
          (org-back-to-heading t)
          (org-end-of-meta-data t)
          (unless (bolp) (insert "\n"))
          (insert cutoff "\n")
          (set-marker-insertion-type moved nil))))
    (org-timegrid-org--sync-history-event event location start end all-day scope)))

(defun org-timegrid-org--timestamp-region (timestamp kind)
  "Return the region to delete for TIMESTAMP of KIND as a cons cell.
Clocks take their whole line, including the recorded duration.
SCHEDULED and DEADLINE values take their planning keyword with them."
  (let ((begin (org-element-property :begin timestamp))
        (end (org-element-property :end timestamp)))
    (cond
     ((eq kind 'clock)
      (save-excursion
        (goto-char begin)
        (cons (line-beginning-position) (min (point-max) (line-beginning-position 2)))))
     ((not (memq kind '(scheduled deadline))) (cons begin end))
     (t
      (save-excursion
        (goto-char begin)
        (let ((label (upcase (symbol-name kind))))
          (unless (and (re-search-backward (concat "\\_<" label ":[ \t]*")
                                           (line-beginning-position) t)
                       (= (match-end 0) begin))
            (user-error "The planning timestamp label changed"))
          (cons (match-beginning 0) end)))))))

(defun org-timegrid-org--current-occurrence (event)
  "Resolve EVENT again after another occurrence changed its source series."
  (let ((key (org-timegrid-org--entry-key event))
        (start (org-timegrid-event-start event)))
    (with-current-buffer (car key)
      (org-with-wide-buffer
       (seq-find
        (lambda (candidate) (= start (org-timegrid-event-start candidate)))
        (mapcan (lambda (anchor)
                  (when (equal key (org-timegrid-org--entry-key anchor))
                    (org-timegrid-org--expand-event anchor start (1+ start))))
                (org-timegrid-org--buffer-events
                 (plist-get (org-timegrid-event-source event) :file))))))))

(defun org-timegrid-org--remove-event (event)
  "Remove EVENT's time, reusing a series' deletion scope during bulk edits."
  (if (and (plist-get (org-timegrid-event-metadata event) :diary)
           (or (org-timegrid-diary--previous-deletion event)
               (org-timegrid-diary--managed-p event)))
      (org-timegrid-diary--delete event)
    (org-timegrid-org--remove-ordinary-event event)))

(defun org-timegrid-org--remove-ordinary-event (event)
  "Remove an ordinary Org EVENT."
  (org-timegrid-org--check-edit event)
  (let* ((marker (plist-get (org-timegrid-event-source event) :marker))
         (start (org-timegrid-event-start event))
         (previous (and org-timegrid-org--transaction-deletions
                        (gethash marker org-timegrid-org--transaction-deletions)))
         (history (plist-get (org-timegrid-event-metadata event) :history)))
    (unless (and previous
                 (or (eq (car previous) 'all)
                     (= start (cdr previous))
                     (and (eq (car previous) 'future) (>= start (cdr previous)))))
      (let ((scope (if previous (car previous)
                     (if history (org-timegrid-org--prepare-history-edit event t) 'all)))
            (current (if previous (org-timegrid-org--current-occurrence event) event)))
        (when current
          (if history
              (org-timegrid-org--update-history-range
               current start (org-timegrid-event-end current) nil t scope)
            (org-timegrid-org--remove-anchor current))
          (when org-timegrid-org--transaction-deletions
            (puthash marker (cons scope start) org-timegrid-org--transaction-deletions)))))))

(defun org-timegrid-org--remove-anchor (event)
  "Remove EVENT's original timestamp without history semantics."
  (let* ((source (org-timegrid-event-source event))
         (marker (plist-get source :marker))
         (timestamp (org-timegrid-org--timestamp-at-marker marker)))
    (org-timegrid-org--validate-event-source event timestamp)
    (org-timegrid-org--with-edit marker
      ;; The cut payload retains this marker for paste.  Keep it on its
      ;; heading before deleting the timestamp underneath it, and advance
      ;; it when paste inserts text at the end of the preceding heading.
      (save-excursion
        (goto-char marker)
        (org-back-to-heading t)
        (set-marker marker (point))
        (set-marker-insertion-type marker t))
      (let ((region (org-timegrid-org--timestamp-region
                     timestamp (plist-get source :kind))))
        (delete-region (car region) (cdr region))
        (goto-char (car region))
        ;; What is left behind belongs to neither the entry nor the
        ;; calendar: a gap between two values sharing a planning line,
        ;; or an empty line where the value stood alone.
        (when (looking-at "[ \t]\\{2,\\}")
          (replace-match " "))
        (when (save-excursion
                (beginning-of-line)
                (looking-at-p "[ \t]*$"))
          (delete-region (line-beginning-position)
                         (min (point-max) (1+ (line-end-position)))))))
    (message "Untimed %s" (org-timegrid-event-title event))))

(defun org-timegrid-org--entry-empty-p (event)
  "Return non-nil when EVENT's heading has no timestamps, diary entries or clocks."
  (let ((marker (plist-get (org-timegrid-event-source event) :marker)))
    (and (markerp marker) (marker-buffer marker)
         (org-with-point-at marker
           (org-element-cache-reset)
           (org-back-to-heading t)
           (narrow-to-region (point) (save-excursion (org-end-of-subtree t t) (point)))
           (let ((tree (org-element-parse-buffer)))
             (not (or (org-element-map tree '(timestamp diary-sexp clock) #'identity nil t)
                      (org-element-map tree 'headline
                        #'org-timegrid-org--diary-timestamps nil t))))))))

(defun org-timegrid-org--entry-key (event)
  "Return a stable identity for EVENT's owning heading."
  (let ((marker (plist-get (org-timegrid-event-source event) :marker)))
    (when (and (markerp marker) (marker-buffer marker))
      (with-current-buffer (marker-buffer marker)
        (org-with-wide-buffer
         (goto-char marker)
         (org-back-to-heading t)
         (cons (current-buffer) (point)))))))

(defun org-timegrid-org--timestamp-timed-p (timestamp)
  "Return non-nil when TIMESTAMP carries a clock start time.
An endpoint is optional.  An entry timed 09:00 with no end is a real
plan, and hiding it made the calendar disagree with the file; it is shown
`org-timegrid-default-duration-minutes' long instead.  Date-only values
still have no place on a time grid."
  (and timestamp
       (memq (org-element-property :type timestamp)
             '(active active-range))
       (integerp (org-element-property :hour-start timestamp))
       (integerp (org-element-property :minute-start timestamp))))

(defun org-timegrid-org--timestamp-range-p (timestamp)
  "Return non-nil when TIMESTAMP has an explicit range, across Org versions."
  (or (org-element-property :range-type timestamp)
      (memq (org-element-property :type timestamp) '(active-range inactive-range))))

(defun org-timegrid-org--timestamp-all-day-p (timestamp)
  "Return non-nil when TIMESTAMP is an active date without a clock time."
  (and timestamp
       (memq (org-element-property :type timestamp)
             '(active active-range))
       (not (integerp (org-element-property :hour-start timestamp)))))

(defun org-timegrid-org--timestamp-all-day-minutes (timestamp endp)
  "Return the exclusive absolute-minute bounds of date-only TIMESTAMP.
ENDP selects the end rather than the start of a timestamp range.
Org writes an inclusive final date, whereas the renderer uses a half-open
interval.  Thus an Org range through August 27 ends internally at the start
of August 28, without displaying or writing an August 28 occurrence."
  (let* ((suffix (if (and endp (org-timegrid-org--timestamp-range-p timestamp))
                     "-end"
                   "-start"))
         (year (org-element-property (intern (format ":year%s" suffix)) timestamp))
         (month (org-element-property (intern (format ":month%s" suffix)) timestamp))
         (day (org-element-property (intern (format ":day%s" suffix)) timestamp))
         (absolute (calendar-absolute-from-gregorian (list month day year))))
    (* (+ absolute (if endp 1 0)) 1440)))

(defun org-timegrid-org--timestamp-endpoint (timestamp endp)
  "Return TIMESTAMP's literal start or end as an absolute minute.
ENDP selects the end.  Do not infer duration or overnight rollover."
  (let* ((suffix (if endp "-end" "-start"))
         (property (lambda (name)
                     (or (org-element-property
                          (intern (concat ":" name suffix)) timestamp)
                         (org-element-property
                          (intern (concat ":" name "-start")) timestamp)))))
    (+ (* (calendar-absolute-from-gregorian
           (mapcar property '("month" "day" "year"))) 1440)
       (* (funcall property "hour") 60)
       (funcall property "minute"))))

(defun org-timegrid-org--timestamp-minutes (timestamp endp)
  "Return TIMESTAMP start or end as an absolute minute.
ENDP selects the endpoint.  A clock-only range whose endpoint is not later
than its start is treated as ending on the following day.  A timestamp
with no end time gets `org-timegrid-default-duration-minutes'."
  (let ((start (org-timegrid-org--timestamp-endpoint timestamp nil)))
    (cond
     ((not endp) start)
     ;; Plain timestamps copy their start into the end properties.
     ((not (org-timegrid-org--timestamp-range-p timestamp))
      (+ start org-timegrid-default-duration-minutes))
     (t (let ((end (org-timegrid-org--timestamp-endpoint timestamp t)))
          (if (<= end start) (+ end 1440) end))))))

(defun org-timegrid-org--timestamp-position (headline timestamp)
  "Return TIMESTAMP's source position within HEADLINE."
  (or (org-element-property :begin timestamp)
      (let ((raw (org-element-property :raw-value timestamp)))
        (save-excursion
          (goto-char (org-element-property :begin headline))
          (when (search-forward raw (org-element-property :end headline) t)
            (match-beginning 0))))))

(defun org-timegrid-org--event-id (file position kind)
  "Build a stable-enough identity for FILE POSITION and KIND."
  (list file position kind))

(defun org-timegrid-org--display-title (headline)
  "Return HEADLINE's visible text using its Org fontification.
Keep the original markup in the event title for editing and copying."
  (save-excursion
    (goto-char (org-element-property :begin headline))
    (font-lock-ensure (line-beginning-position) (line-end-position))
    (looking-at org-complex-heading-regexp)
    (let ((end (or (match-end 4) (line-end-position))) parts)
      (goto-char (or (match-beginning 4) end))
      (while (< (point) end)
        (let* ((display (get-text-property (point) 'display))
               (composition (when (get-text-property (point) 'composition)
                              (find-composition (point) nil nil t))))
          (cond
           ((and (get-text-property (point) 'invisible) (invisible-p (point)))
            (forward-char))
           ((stringp display)
            (push display parts)
            (goto-char (next-single-property-change (point) 'display nil end)))
           ((nth 3 composition)
            (push (concat (nth 2 composition)) parts)
            (goto-char (min end (nth 1 composition))))
           (t (push (char-to-string (char-after)) parts)
              (forward-char)))))
      (apply #'concat (nreverse parts)))))

(defun org-timegrid-org--event
    (file headline timestamp kind &optional all-day bounds)
  "Create a calendar event for FILE HEADLINE TIMESTAMP of KIND.
ALL-DAY records that the timestamp has dates but no times.
BOUNDS, when non-nil, supplies resolved (START . END) absolute minutes."
  (let* ((todo (org-element-property :todo-keyword headline))
         (begin (org-timegrid-org--timestamp-position
                 headline timestamp)))
    (unless begin
      (error "Cannot locate Org timestamp source for %s"
             (org-element-property :raw-value timestamp)))
    (org-timegrid-event-create
     :id (org-timegrid-org--event-id file begin kind)
     :title (or (org-element-property :raw-value headline) "Untitled")
     :start (cond (bounds (car bounds))
                  (all-day (org-timegrid-org--timestamp-all-day-minutes timestamp nil))
                  (t (org-timegrid-org--timestamp-minutes timestamp nil)))
     :end (cond (bounds (cdr bounds))
                (all-day (org-timegrid-org--timestamp-all-day-minutes timestamp t))
                (t (org-timegrid-org--timestamp-minutes timestamp t)))
     :all-day all-day
     :tags (org-timegrid-org--tags headline)
     ;; `org-timegrid-org--mark-latest-done' promotes this to `done'
     ;; on whichever of the heading's events is latest.
     :state todo
     :color (funcall org-timegrid-org-color-function headline)
     :source (list :file file :marker (copy-marker begin) :kind kind)
     :metadata
     (list :display-title (org-timegrid-org--display-title headline)
           :raw-value (or (org-element-property :raw-value timestamp)
                          (org-element-property :value timestamp))
           :repeater-type (org-element-property :repeater-type timestamp)
           :repeater-value (org-element-property :repeater-value timestamp)
           :repeater-unit (org-element-property :repeater-unit timestamp)))))

(defun org-timegrid-org--add-months (absolute-minute months)
  "Add MONTHS to ABSOLUTE-MINUTE while preserving its wall-clock time."
  (let* ((absolute-day (floor absolute-minute 1440))
         (minute-of-day (% absolute-minute 1440))
         (date (calendar-gregorian-from-absolute absolute-day))
         (month-index (+ (* (nth 2 date) 12) (1- (nth 0 date)) months))
         (year (floor month-index 12))
         (month (1+ (% month-index 12)))
         (day (min (nth 1 date) (calendar-last-day-of-month month year))))
    (+ (* (calendar-absolute-from-gregorian (list month day year)) 1440)
       minute-of-day)))

(defun org-timegrid-org--next-repetition
    (absolute-minute value unit)
  "Advance ABSOLUTE-MINUTE by repeater VALUE and UNIT."
  (pcase unit
    ('hour (+ absolute-minute (* value 60)))
    ('day (+ absolute-minute (* value 1440)))
    ('week (+ absolute-minute (* value 7 1440)))
    ('month (org-timegrid-org--add-months absolute-minute value))
    ('year (org-timegrid-org--add-months absolute-minute (* value 12)))
    (_ (error "Unsupported Org repeater unit: %S" unit))))

(defun org-timegrid-org--expand-event (event query-start query-end)
  "Expand EVENT occurrences intersecting QUERY-START through QUERY-END.
With nil QUERY-END, return only the first occurrence starting at or after
QUERY-START.  Both queries respect the event's history cutoff."
  (let* ((metadata (org-timegrid-event-metadata event))
         (value (plist-get metadata :repeater-value))
         (unit (plist-get metadata :repeater-unit))
         (base-start (org-timegrid-event-start event))
         (duration (- (org-timegrid-event-end event) base-start))
         (earliest (if query-end (1+ (- query-start duration)) query-start))
         (until (plist-get metadata :history-until))
         (limit (if (and query-end until) (min query-end until)
                  (or query-end until))))
    (cond
     ((or (plist-get metadata :cancelled) (and limit (>= earliest limit))) nil)
     ((not (and (integerp value) (> value 0) unit))
      (and (>= base-start earliest)
           (or (null limit) (< base-start limit))
           (list event)))
     (t
      (let* ((step (pcase unit
                     ('hour (* value 60))
                     ('day (* value 1440))
                     ('week (* value 7 1440))))
             (occurrence-start
              (if step
                  (+ base-start
                     (* step (max 0 (ceiling (- earliest base-start) step))))
                base-start))
             (iterations 0)
             occurrences)
        (while (and (or (null limit) (< occurrence-start limit))
                    (or query-end (null occurrences))
                    (< iterations 100000))
          (when (>= occurrence-start earliest)
            (let ((occurrence (copy-org-timegrid-event event)))
              (setf (org-timegrid-event-id occurrence)
                    (list (org-timegrid-event-id event)
                          occurrence-start)
                    (org-timegrid-event-start occurrence)
                    occurrence-start
                    (org-timegrid-event-end occurrence)
                    (+ occurrence-start duration)
                    (org-timegrid-event-source occurrence)
                    (copy-sequence (org-timegrid-event-source event))
                    (org-timegrid-event-metadata occurrence)
                    (copy-sequence metadata))
              (push occurrence occurrences)))
          (let ((next (org-timegrid-org--next-repetition
                       occurrence-start value unit)))
            (unless (> next occurrence-start)
              (error "Org repeater did not advance: %S" event))
            (setq occurrence-start next
                  iterations (1+ iterations))))
        (when (= iterations 100000)
          (error "Org repeater expansion exceeded safety limit"))
        (nreverse occurrences))))))

(defun org-timegrid-org--next-occurrence (event)
  "Return the next occurrence after EVENT, within its history cutoff."
  (car (org-timegrid-org--expand-event event (1+ (org-timegrid-event-start event)) nil)))

(defun org-timegrid-org--mark-latest-done (events todo)
  "Mark the latest of EVENTS as done when heading keyword TODO is done.
A heading's done state isn't a property of any one timestamp, so
marking every timestamp done erases history: earlier occurrences
already happened and shouldn't change appearance just because the
heading was later marked done or cancelled.  Only the latest timestamp
reflects the current state; the rest keep their plain TODO keyword."
  (when (and events (member todo org-done-keywords))
    (let ((latest (apply #'max (mapcar #'org-timegrid-event-start events))))
      (dolist (event events)
        (when (= (org-timegrid-event-start event) latest)
          (setf (org-timegrid-event-state event) 'done)))))
  events)

(defun org-timegrid-org--check-edit (event &optional _deleting)
  "Reject calendar mutations of view-only EVENTs."
  (when (plist-get (org-timegrid-event-metadata event) :diary)
    (user-error "Diary entries are view only; edit the expression directly in the source (RET)"))
  (when (plist-get (org-timegrid-event-metadata event) :running)
    (user-error "Stop the running clock before editing it")))

(defun org-timegrid-org--managed-diary-p (event)
  "Return non-nil when EVENT is a diary rule Timegrid manages."
  (and (plist-get (org-timegrid-event-metadata event) :diary)
       (org-timegrid-diary--managed-p event)))

(defun org-timegrid-org--prepare-diary-edit (event)
  "Allow range editing of managed diary EVENTs."
  (unless (org-timegrid-org--managed-diary-p event)
    (org-timegrid-org--check-edit event)))

(defun org-timegrid-org--clock-event (file headline clock &optional query-start query-end)
  "Return HEADLINE's CLOCK in FILE when it passes the calendar filter.
Optional QUERY-START and QUERY-END limit clocks to intersecting minutes."
  (let* ((timestamp (org-element-property :value clock))
         (running (eq (org-element-property :status clock) 'running))
         (start (org-timegrid-org--timestamp-minutes timestamp nil))
         (end (if running
                  (floor (org-timegrid-current-calendar-minute))
                (org-timegrid-org--timestamp-endpoint timestamp t))))
    ;; Give a newly started clock one minute so it is immediately visible.
    (when (and (or (> end start) (and running (= end start)))
               (or (null query-start) (> (max (1+ start) end) query-start))
               (or (null query-end) (< start query-end))
               (funcall org-timegrid-org-filter-function headline timestamp))
      (let ((event (org-timegrid-org--event file headline timestamp 'clock)))
        (setf (org-timegrid-event-end event) (max (1+ start) end)
              (org-timegrid-event-metadata event)
              (append (org-timegrid-event-metadata event)
                      (list :clock t :running running
                            :prepare-edit #'org-timegrid-org--check-edit)))
        event))))

(defun org-timegrid-org--diary-parts (element)
  "Return ELEMENT's diary expression and trailing text as a cons cell."
  (let* ((timestamp (eq (org-element-type element) 'timestamp))
         (raw (org-element-property (if timestamp :raw-value :value) element))
         (text (substring raw (if timestamp 3 2) (and timestamp -1)))
         (end (cdr (read-from-string text))))
    (cons (substring text 0 end) (string-trim (substring text end)))))

(defun org-timegrid-org--diary-times (text)
  "Return TEXT's first time range as (START END) minutes, or nil.
END is nil for a time without an explicit end."
  (when (string-match org-plain-time-of-day-regexp text)
    (let ((times (list (match-string 1 text) (match-string 8 text))))
      (mapcar (lambda (time)
                (when time
                  (let ((military (org-get-time-of-day time)))
                    (+ (* (/ military 100) 60) (% military 100)))))
              times))))

(defun org-timegrid-org--diary-event (file headline element day text index)
  "Build HEADLINE's diary ELEMENT occurrence in FILE on DAY from TEXT.
INDEX distinguishes multiple results on the same date."
  (let* ((times (org-timegrid-org--diary-times text))
         (midnight (* day 1440))
         (start (+ midnight (or (car times) 0)))
         (end (cond
               ((null times) (+ start 1440))
               ((null (cadr times)) (+ start org-timegrid-default-duration-minutes))
               (t (let ((end (+ midnight (cadr times))))
                    (if (> end start) end (+ end 1440))))))
         (event (org-timegrid-org--event file headline element 'diary (null times)
                                         (cons start end))))
    (setf (org-timegrid-event-id event) (list (org-timegrid-event-id event) day index)
          (org-timegrid-event-metadata event)
          (append (org-timegrid-event-metadata event)
                  (list :diary t :prepare-edit #'org-timegrid-org--prepare-diary-edit)))
    (when (and (eq (org-element-type element) 'diary-sexp)
               (not (string-empty-p text)))
      (setf (org-timegrid-event-title event) text
            (plist-get (org-timegrid-event-metadata event) :display-title) text))
    event))

(defun org-timegrid-org--diary-events (file headline element start end)
  "Resolve HEADLINE's diary ELEMENT in FILE for the bounded START/END query."
  (when (funcall org-timegrid-org-filter-function headline element)
    (condition-case err
        (pcase-let ((`(,expression . ,entry) (org-timegrid-org--diary-parts element))
                    (literal (eq (org-element-type element) 'timestamp))
                    ;; Avoid Agenda's sleep on each failed date; report once below.
                    (calendar-debug-sexp t))
          (save-excursion
            (goto-char (org-timegrid-org--timestamp-position headline element))
            ;; Include the preceding day for overnight events.
            (cl-loop for day from (1- (floor start 1440)) below (ceiling end 1440)
                     for date = (calendar-gregorian-from-absolute day)
                     for result = (org-diary-sexp-entry expression entry date)
                     when result append
                     (cl-loop for text in (if literal (list entry) (ensure-list result))
                              for index from 0 append
                              (org-timegrid-org--expand-event
                               (org-timegrid-org--diary-event
                                file headline element day text index)
                               start end)))))
      (error
       (message "Skipping diary entry in %s: %s" file (error-message-string err))
       nil))))

(defun org-timegrid-org--diary-timestamps (headline)
  "Find diary timestamps accepted by Agenda in HEADLINE's own text."
  (save-excursion
    (goto-char (org-element-property :begin headline))
    (let* ((section (car (org-element-contents headline)))
           (end (if (eq (org-element-type section) 'section)
                    (org-element-property :end section)
                  (line-end-position))))
      (when (search-forward "<%%(" end t)
        (let ((org-element--timestamp-regexp
               ;; Org <9.7 omits times after diary expressions.
               (if (version< (org-version) "9.7")
                   (concat org-element--timestamp-regexp
                           "\\|<%%([^>\n]+)[ \t]+[012]?[0-9]:[0-5][0-9]"
                           "\\(?:-[012]?[0-9]:[0-5][0-9]\\)?>")
                 org-element--timestamp-regexp)))
          (cl-loop
           for timestamp = (save-excursion
                             (goto-char (match-beginning 0))
                             (when (and (org-at-timestamp-p 'agenda)
                                        (not (org-at-planning-p)))
                               (org-element-timestamp-parser)))
           when (eq (org-element-property :type timestamp) 'diary) collect timestamp
           while (search-forward "<%%(" end t)))))))

(defun org-timegrid-org--headline-schedule (file headline history)
  "Return HEADLINE's planned events in FILE, annotating HISTORY when enabled."
  (let (events)
    (cl-flet
        ((add (timestamp kind)
           (let* ((type (org-element-property :type timestamp))
                  (cancelled
                   (and history (eq kind 'timestamp)
                        (memq type '(inactive inactive-range))
                        (save-excursion
                          (goto-char (org-element-property :begin timestamp))
                          (looking-back "CANCELLED: [ \t]*" (line-beginning-position))))))
             (when (or cancelled
                       (and (memq type '(active active-range))
                            (funcall org-timegrid-org-filter-function headline timestamp)))
               (let ((event (org-timegrid-org--event
                             file headline timestamp kind
                             (not (org-element-property :hour-start timestamp)))))
                 (when cancelled
                   (setf (plist-get (org-timegrid-event-metadata event) :cancelled) t))
                 (push event events))))))
      (add (org-element-property :scheduled headline) 'scheduled)
      (add (org-element-property :deadline headline) 'deadline)
      (org-element-map (org-timegrid-org--headline-content headline) 'timestamp
        (lambda (timestamp)
          (add timestamp 'timestamp)
          nil)
        nil nil 'planning))
    (if history (org-timegrid-org--history-events events) events)))

(defun org-timegrid-org--buffer-events (&optional file query-start query-end)
  "Extract calendar events from the current Org buffer.
FILE defaults to the variable `buffer-file-name'.  Optional QUERY-START and
QUERY-END bound diary evaluation and exclude clocks outside the range.
Other planned timestamps remain unbounded so repeaters can expand later."
  (let* ((file (or file buffer-file-name (buffer-name)))
         (show-diary (and org-timegrid-org-show-diary query-start query-end))
         (tree (org-element-parse-buffer))
         ;; Share Agenda's memoization within this query, never stale global values.
         (org--diary-sexp-entry-cache (make-hash-table :test #'equal))
         events)
    (org-element-map tree 'headline
      (lambda (headline)
        (let ((history (save-excursion
                         (goto-char (org-element-property :begin headline))
                         (org-timegrid-org--repeater-history-p)))
              (content (org-timegrid-org--headline-content headline)))
          (when show-diary
            (dolist (timestamp (org-timegrid-org--diary-timestamps headline))
              (setq events (nconc (org-timegrid-org--diary-events
                                  file headline timestamp query-start query-end)
                                 events))))
          (when org-timegrid-org-show-clocks
            (org-element-map content 'clock
              (lambda (clock)
                (when-let* ((event (org-timegrid-org--clock-event
                                   file headline clock query-start query-end)))
                  (push event events)))))
          (when show-diary
            (org-element-map content 'diary-sexp
              (lambda (element)
                (setq events (nconc (org-timegrid-org--diary-events
                                    file headline element query-start query-end)
                                   events)))))
          (setq events
                (nconc (org-timegrid-org--mark-latest-done
                        (org-timegrid-org--headline-schedule file headline history)
                        (org-element-property :todo-keyword headline))
                       events))))
      nil nil 'section)
    (nreverse events)))

(defvar-local org-timegrid-org--events-cache nil)

(defun org-timegrid-org--cached-events (file start end)
  "Return FILE's events for START through END, reusing nearby queries.
The cache lives in the source buffer, so edits, undo, and buffer reverts
invalidate it without installing change hooks in the user's Org files."
  (let* ((key (list (buffer-chars-modified-tick) file
                    org-timegrid-org-filter-function org-timegrid-org-color-function
                    (copy-tree
                     (list org-timegrid-org-show-clocks org-timegrid-org-show-repeaters
                           org-timegrid-org-show-diary org-timegrid-org-repeater-history org-timegrid-org-show-done
                           org-timegrid-org-exclude-tags org-timegrid-org-tag-color-alist
                           org-todo-keywords-1 org-done-keywords org-use-property-inheritance
                           org-hide-emphasis-markers org-link-descriptive
                           org-pretty-entities org-pretty-entities-include-sub-superscripts
                           org-display-custom-times org-time-stamp-custom-formats))))
         (minute (floor (float-time) 60))
         (cache org-timegrid-org--events-cache))
    (unless (and (not (plist-get org-timegrid-query-options :force))
                 (equal key (nth 0 cache))
                 (<= (or (nth 1 cache) start) start)
                 (>= (or (nth 2 cache) end) end)
                 (or (not (nth 4 cache)) (= minute (nth 5 cache))))
      (let* ((range (plist-get org-timegrid-query-options :cache-range))
             (from (min start (or (car range) (- start (* 14 1440)))))
             (to (max end (or (cdr range) (+ end (* 7 1440)))))
             (events (mapcan (lambda (event)
                               (org-timegrid-org--expand-event event from to))
                             (org-timegrid-org--buffer-events file from to))))
        (setq cache (list key from to events
                          (seq-some (lambda (event)
                                      (plist-get (org-timegrid-event-metadata event) :running))
                                    events)
                          minute)
              org-timegrid-org--events-cache cache)))
    (seq-filter (lambda (event)
                  (and (< (org-timegrid-event-start event) end)
                       (> (org-timegrid-event-end event) start)))
                (nth 3 cache))))

(defun org-timegrid-org--list-events (start end)
  "Return Org events intersecting absolute minutes START through END."
  (cl-loop for file in (org-timegrid-org--files)
           append
           (with-current-buffer (find-file-noselect file)
             (org-with-wide-buffer
              (org-timegrid-org--cached-events file start end)))))

(defun org-timegrid-org--visit-event (event)
  "Visit the Org heading that owns EVENT."
  (let* ((source (org-timegrid-event-source event))
         (marker (plist-get source :marker)))
    (unless (and (markerp marker) (marker-buffer marker))
      (user-error "The Org source marker is no longer live"))
    (pop-to-buffer-same-window (marker-buffer marker))
    (goto-char marker)
    (unless (plist-get (org-timegrid-event-metadata event) :diary)
      (org-back-to-heading t))
    (org-fold-show-context)))

(defun org-timegrid-org-selected-marker ()
  "Return the Org heading marker for the selected calendar block.
Signal a user error if no block is selected, its backend is not Org, or
  its source entry is no longer available."
  (let* ((block (org-timegrid--selected-block))
         (event (org-timegrid-block-event block))
         (source (and event (org-timegrid-event-source event)))
         (marker (plist-get source :marker)))
    (unless (and (markerp marker) (marker-buffer marker))
      (user-error "The selected block has no Org source entry"))
    marker))

(defun org-timegrid-org--heading-location (marker)
  "Return MARKER's Org heading as a buffer-position pair."
  (unless (and (markerp marker) (marker-buffer marker))
    (user-error "The selected block has no live Org source entry"))
  (with-current-buffer (marker-buffer marker)
    (org-with-wide-buffer
     (goto-char marker)
     (org-back-to-heading t)
     (cons (current-buffer) (point)))))

(defun org-timegrid-org--run-at (command buffer position &optional heading)
  "Run COMMAND interactively in BUFFER at POSITION, then refresh the calendar.
When HEADING is non-nil, move to the containing Org heading first."
  (unless (commandp command)
    (user-error "%S is not an interactive command" command))
  (let ((calendar (current-buffer)))
    (unwind-protect
        (save-window-excursion
          (with-current-buffer buffer
            (save-restriction
              (widen)
              (goto-char position)
              (when heading (org-back-to-heading t))
              (call-interactively command))))
      (when (buffer-live-p calendar)
        (with-current-buffer calendar
          (org-timegrid--refresh-data))))))

(defun org-timegrid-org--run-selected-command (command)
  "Run Org COMMAND at the selected calendar entry."
  (pcase-let ((`(,buffer . ,position)
               (org-timegrid-org--heading-location
                (org-timegrid-org-selected-marker))))
    (org-timegrid-org--run-at command buffer position t)))

(defun org-timegrid-org--agenda-location (source-marker)
  "Return an Agenda buffer-position pair for SOURCE-MARKER."
  (let ((source (org-timegrid-org--heading-location source-marker)))
    (or
     (catch 'found
       (dolist (buffer (buffer-list))
         (with-current-buffer buffer
           (when (derived-mode-p 'org-agenda-mode)
             (save-excursion
               (goto-char (point-min))
               (while (not (eobp))
                 (let ((marker (or (org-get-at-bol 'org-hd-marker)
                                   (org-get-at-bol 'org-marker))))
                   (when (and (markerp marker)
                              (equal (org-timegrid-org--heading-location marker)
                                     source))
                     (throw 'found (cons buffer (point)))))
                 (forward-line 1)))))))
     (user-error "The selected entry is not present in a live Org Agenda buffer"))))

(defun org-timegrid-org--run-selected-agenda-command (command)
  "Run Agenda COMMAND on the line for the selected calendar entry."
  (pcase-let ((`(,buffer . ,position)
               (org-timegrid-org--agenda-location
                (org-timegrid-org-selected-marker))))
    (org-timegrid-org--run-at command buffer position)))

;;;###autoload
(defun org-timegrid-org-quick-add (&optional entry start)
  "Add tasks in free gaps at or after START, before midnight.
ENTRY is a (TITLE . MARKER) pair or a list of such pairs.  Nil prompts
for tasks or new titles using `completing-read-multiple'; separate them
with `crm-separator' (commas by default).  Tasks are added in selection order.
A nil marker creates a new capture entry.  Use the task's latest explicit
block duration, or `org-timegrid-default-duration-minutes' when absent.
START is an absolute Gregorian minute, or nil for now rounded up to
`org-timegrid-slot-minutes'.
Interactively, use the visible calendar cursor when on the timed grid,
otherwise now.  Existing blocks stay in place.  All tasks must fit;
the additions form one undo step."
  (interactive
   (list nil (and (derived-mode-p 'org-timegrid-mode)
                  (org-timegrid--cursor-visible-p)
                  (eq (org-timegrid--cursor-state-surface
                       (org-timegrid--cursor)) 'grid)
                  (org-timegrid--cursor-calendar-minute))))
  (setq entry (or entry (org-timegrid-org-read-entry t)))
  (when (stringp (car entry)) (setq entry (list entry)))
  (unless entry
    (user-error "Enter a task title"))
  (let* ((requested-start
          (pcase start
            ('nil (org-timegrid-current-calendar-minute))
            ((pred integerp) start)
            (_ (user-error "START must be an absolute minute or nil"))))
         ;; Keep the requested day even when rounding now crosses midnight.
         (day-start (* 1440 (floor requested-start 1440)))
         (day-end (+ day-start 1440))
         ;; Explicit times stay exact; only now rounds up to a grid slot.
         (search-start (if start requested-start
                         (* org-timegrid-slot-minutes
                            (ceiling requested-start org-timegrid-slot-minutes))))
         (events (org-timegrid-org--list-events day-start day-end)))
    (org-timegrid-org--transaction
     (lambda ()
       (dolist (task entry)
         (when (string-empty-p (string-trim (car task)))
           (user-error "Enter a task title"))
         (let* ((marker (cdr task))
                (duration
                 (or (and marker
                          (org-with-point-at marker
                            (org-timegrid-org--heading-last-duration
                             (org-timegrid-org--parse-heading-at-point))))
                     org-timegrid-default-duration-minutes))
                (slot (org-timegrid-next-free-slot
                       events search-start day-end duration)))
           (unless slot
             (user-error "No free %d-minute slot left on %s"
                         duration (org-timegrid-org--format-date (/ day-start 1440))))
           (setq search-start (+ slot duration))
           (org-timegrid-org--create-event
            (car task) slot search-start nil marker 'timed)))))
    (org-timegrid-org--refresh-clocks)))

(defun org-timegrid-org-command (command)
  "Return an interactive wrapper to run Org COMMAND on the selected entry."
  (lambda ()
    (interactive)
    (org-timegrid-org--run-selected-command command)))

(defun org-timegrid-org-agenda-command (command)
  "Return an interactive wrapper to run Agenda COMMAND on the selected entry."
  (lambda ()
    (interactive)
    (org-timegrid-org--run-selected-agenda-command command)))

(defalias 'org-timegrid-org-set-tags
  (org-timegrid-org-command #'org-set-tags-command)
  "Set tags on the selected calendar entry, then refresh the calendar.")

(defalias 'org-timegrid-org-open-at-point
  (org-timegrid-org-command #'org-open-at-point)
  "Open the link at the selected calendar entry's Org heading.")

(defalias 'org-timegrid-org-todo
  (org-timegrid-org-command #'org-todo)
  "Change the selected calendar entry's TODO state, then refresh the calendar.")

(defalias 'org-timegrid-org-clock-in
  (org-timegrid-org-command #'org-clock-in)
  "Clock in to the selected calendar entry, then refresh the calendar.")

(defalias 'org-timegrid-org-clock-out
  (org-timegrid-org-command #'org-clock-out)
  "Clock out from the selected calendar entry, then refresh the calendar.")

(defalias 'org-timegrid-org-priority
  (org-timegrid-org-command #'org-priority)
  "Set the selected calendar entry's priority, then refresh the calendar.")

(defalias 'org-timegrid-org-set-effort
  (org-timegrid-org-command #'org-set-effort)
  "Set the selected calendar entry's effort, then refresh the calendar.")

(defalias 'org-timegrid-org-add-note
  (org-timegrid-org-command #'org-add-note)
  "Add a note to the selected calendar entry, then refresh the calendar.")

(defalias 'org-timegrid-org-refile
  (org-timegrid-org-command #'org-refile)
  "Refile the selected calendar entry, then refresh the calendar.")

(defalias 'org-timegrid-org-archive
  (org-timegrid-org-command #'org-archive-subtree-default)
  "Archive the selected calendar entry, then refresh the calendar.")

(defvar org-timegrid-org-backend
  (org-timegrid-backend-create
   :name "Org"
   :list-function #'org-timegrid-org--list-events
   :create-function #'org-timegrid-org--create-event
   :update-function #'org-timegrid-org--update-event-range
   :delete-function #'org-timegrid-org--remove-event
   :delete-entry-function #'org-timegrid-org--remove-entry
   :undo-function #'org-timegrid-org--undo
   :transaction-function #'org-timegrid-org--transaction
   :entry-empty-function #'org-timegrid-org--entry-empty-p
   :entry-key-function #'org-timegrid-org--entry-key
   :visit-function #'org-timegrid-org--visit-event
   :read-entry-function #'org-timegrid-org-read-entry
   :read-timestamp-function #'org-timegrid-org-read-timestamp)
  "Org backend used by the integrated Week view.")

(defun org-timegrid-org--refresh-clocks ()
  "Refresh Org calendars after a native Org clock operation."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (and (derived-mode-p 'org-timegrid-mode)
                 (eq org-timegrid--backend org-timegrid-org-backend))
        (org-timegrid--data-tick buffer)))))

(defun org-timegrid-org--clock-changed ()
  "Refresh after Org finishes updating its clock state."
  (run-at-time 0 nil #'org-timegrid-org--refresh-clocks))

(dolist (hook '(org-clock-in-hook org-clock-out-hook org-clock-cancel-hook))
  (add-hook hook #'org-timegrid-org--clock-changed))

(defun org-timegrid-org-read-timestamp (absolute-start duration)
  "Read a start, and possibly a duration, through the Org date prompt.
The prompt is prefilled from ABSOLUTE-START so accepting it costs one
key.  A typed time range such as `10:00-11:30' carries the duration, and
that is returned; otherwise the duration is nil and the caller asks for
it.  DURATION is unused because only a typed range can supply one here."
  (ignore duration)
  (let* ((day (floor absolute-start 1440))
         (minute (% absolute-start 1440))
         (date (calendar-gregorian-from-absolute day))
         (default-time (encode-time 0 (% minute 60) (/ minute 60)
                                    (nth 1 date) (nth 0 date) (nth 2 date)))
         (org-time-was-given nil)
         (org-end-time-was-given nil)
         (answer (org-timegrid-calendar-read-date
                  org-timegrid-org-backend t nil nil "Time"
                  default-time))
         (parsed (org-parse-time-string answer))
         (clock (+ (* 60 (nth 2 parsed)) (nth 1 parsed)))
         (start (+ (* 1440 (calendar-absolute-from-gregorian
                            (list (nth 4 parsed) (nth 3 parsed) (nth 5 parsed))))
                   clock))
         ;; `org-end-time-was-given' is how `org-schedule' picks up a typed
         ;; range, and it is the only reliable signal that one was given.
         (end (and (stringp org-end-time-was-given)
                   (string-match "\\([0-9]+\\):\\([0-9]+\\)"
                                 org-end-time-was-given)
                   (+ (* 60 (string-to-number
                             (match-string 1 org-end-time-was-given)))
                      (string-to-number
                       (match-string 2 org-end-time-was-given))))))
    (cons start (and end (+ (- end clock) (if (<= end clock) 1440 0))))))

;;;###autoload
(defun org-timegrid-week (&optional absolute-date)
  "Open the Org-backed week containing ABSOLUTE-DATE."
  (interactive)
  (org-timegrid-open org-timegrid-org-backend absolute-date))

(provide 'org-timegrid-org)
;;; org-timegrid-org.el ends here
