;;; ivy-rexel.el --- Ivy integration for Rexel -*- lexical-binding: t; -*-

;; Session requests and preview handling adapted from dakra/rexel's
;; extensions/consult-rexel/consult-rexel.el, revision a89dd50.
;; Copyright (c) 2026 Daniel Kraus <daniel@kraus.my>
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Package-Requires: ((emacs "28.1") (ivy "0.15.0") (rexel "0.6.0"))

;;; Commentary:
;; `ivy-rexel', `ivy-rexel-project' and `ivy-rexel-tab' offer live previews.
;; M-o exposes session and block actions.  `ivy-rexel-mode' also adds an R
;; action to Ivy buffer pickers and previews to Rexel's own choice prompts.
;; The server protocol helpers are private Rexel APIs; this extension is
;; maintained together with the pinned Rexel package in packages.el.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'ivy)
(require 'rexel)
(require 'rexel-project)

(defgroup ivy-rexel nil "Rex terminals in Ivy." :group 'rexel)
(defcustom ivy-rexel-preview t
  "Whether selecting a candidate previews its terminal or layout."
  :type 'boolean :group 'ivy-rexel)
(defcustom ivy-rexel-include-ghostel-buffers t
  "Whether the main and project pickers also include local Ghostel buffers."
  :type 'boolean :group 'ivy-rexel)
(defvar ivy-rexel--history nil)
(defconst ivy-rexel--preview-bytes 16384)
(defconst ivy-rexel--attach-all
  '("session.attach_all" ((event_scope . "session"))))

(defun ivy-rexel--session-name (conn label)
  "Qualify LABEL with CONN's remote host, when any."
  (if (and conn (rexel--conn-host conn))
      (format "%s@%s" label (rexel--conn-host conn))
    label))

(defun ivy-rexel--session-block-p (conn sid buffer)
  "Whether BUFFER belongs to session SID on CONN."
  (and (buffer-live-p buffer) (rexel-block-p buffer)
       (eq (buffer-local-value 'rexel--conn buffer) conn)
       (equal (rexel-session-id buffer) sid)))

(defun ivy-rexel--shown-p (conn sid)
  "Whether session SID on CONN already has a block buffer."
  (seq-some (apply-partially #'ivy-rexel--session-block-p conn sid)
            (rexel-block-buffers)))

(defun ivy-rexel--list-sessions (conns callback)
  "Call CALLBACK once with session items from CONNS, after at most 1.5 s.
Fetch program status for sessions without buffers.  Late replies cannot
change a completed list; each invocation owns its own data."
  (let ((pending 0) (collecting t) items timer)
    (cl-labels
        ((finish ()
           (when timer
             (cancel-timer timer)
             (setq timer nil)
             (funcall callback (nreverse items))))
         (request (conn method params handler)
           (when timer
             (cl-incf pending)
             (let (completed)
               (cl-labels
                   ((complete (result err)
                      (unless completed
                        (setq completed t)
                        (when timer
                          (unwind-protect (funcall handler result err)
                            (cl-decf pending)
                            (when (and (zerop pending) (not collecting)) (finish)))))))
                 (condition-case err
                     (rexel--request conn method params #'complete)
                   (error (complete nil `((code . "transport")
                                          (message . ,(error-message-string err))))))))))
         (block-status (conn sid item block)
           (when (and (equal (alist-get 'creator_name block) "com.superlogical.terminal")
                      (equal (alist-get 'placement block) "placed"))
             (request
              conn "com.superlogical.terminal.program_status"
              `((session_id . ,sid) (block_id . ,(alist-get 'block_id block)))
              (lambda (result _err)
                (seq-doseq (record (alist-get 'records result))
                  (push (rexel--status-entry record (alist-get 'effective_app record))
                        (plist-get item :status)))))))
         (session-item (conn session)
           (let* ((sid (alist-get 'session_id session))
                  (item (list :kind 'session :conn conn :sid sid
                              :name (ivy-rexel--session-name conn (alist-get 'label session))
                              :status nil)))
             (push item items)
             (unless (ivy-rexel--shown-p conn sid)
               (request conn "session.list_blocks" `((session_id . ,sid))
                        (lambda (result _err)
                          (seq-doseq (block (alist-get 'blocks result))
                            (block-status conn sid item block))))))))
      (setq timer (run-at-time 1.5 nil #'finish))
      (dolist (conn conns)
        (apply
         #'request conn
         `(,@ivy-rexel--attach-all
           ,(lambda (result err)
              (if err
                  (message "Rex sessions: %s" (rexel--error-string err))
                (seq-doseq (session (alist-get 'sessions result))
                  (session-item conn session)))))))
      (setq collecting nil)
      (when (zerop pending) (finish)))))

(defun ivy-rexel--block-text (conn sid bid callback)
  "Fetch the last `ivy-rexel--preview-bytes' of BID for CALLBACK."
  (let ((params `((session_id . ,sid) (block_id . ,bid))))
    (rexel--request
     conn "com.superlogical.terminal.format"
     `(,@params (args . ((format . "text") (trim . t)
                        (max_bytes . ,ivy-rexel--preview-bytes))))
     (lambda (result err)
       (unless err
         (if (not (alist-get 'id result))
             (funcall callback (or (alist-get 'content result) ""))
           (let ((offset (max 0 (- (alist-get 'total result)
                                   ivy-rexel--preview-bytes))))
             (rexel--request
              conn "com.superlogical.terminal.blob_read"
              `(,@params (args . ((id . ,(alist-get 'id result)) (offset . ,offset))))
              (lambda (result err)
                (unless err
                  (let ((text (or (alist-get 'data result) "")))
                    (funcall callback
                             (if (zerop offset) text
                               (replace-regexp-in-string "\\`[^\n]*\n" "" text))))))))))))))

(defun ivy-rexel--block-items (&optional conn sid root)
  "Return terminal items, optionally restricted to CONN/SID or project ROOT."
  (let (items)
    (dolist (buffer (buffer-list))
      (with-current-buffer buffer
        (when (if (rexel-block-p buffer)
                  (or (not conn) (ivy-rexel--session-block-p conn sid buffer))
                (and ivy-rexel-include-ghostel-buffers
                     (derived-mode-p 'ghostel-mode)
                     (or (not root)
                         (string-prefix-p (file-name-as-directory root)
                                          default-directory))))
          (push (list :kind 'buffer :buffer buffer :conn rexel--conn
                      :sid (rexel-session-id) :name (buffer-name)
                      :group (if (rexel-block-p)
                                 (ivy-rexel--session-name
                                  rexel--conn (or (rexel-session-label) "disconnected"))
                               "Ghostel"))
                items))))
    (nreverse items)))

(defun ivy-rexel--candidates (items)
  "Name ITEMS uniquely without using display names as their identities."
  (let ((seen (make-hash-table :test #'equal)))
    (mapcar
     (lambda (item)
       (let* ((kind (plist-get item :kind))
              (annotation
               (pcase kind
                 ('buffer (ghostel-annotate-buffer (plist-get item :buffer)))
                 ('session (ghostel-status-label (plist-get item :status)))))
              (base (format "[%s] %s%s%s"
                            (or (plist-get item :group) kind)
                            (plist-get item :name)
                            (if annotation "  " "") (or annotation "")))
              (label base) (n 1))
         (while (gethash label seen)
           (setq label (format "%s <%d>" base (cl-incf n))))
         (puthash label t seen)
         (cons label item)))
     items)))

(defun ivy-rexel--preview-state ()
  "Return a preview closure accepting ACTION and ITEM.
Restore only the preview's own windows.  A generation token prevents
late network replies from changing the display after quit or resume."
  (let (window original start point created scratch current token texts)
    (cl-labels
        ((restore ()
           (dolist (w created)
             (when (window-live-p w) (ignore-errors (delete-window w))))
           (setq created nil)
           (when (and (window-live-p window) (buffer-live-p original))
             (set-window-buffer window original)
             (set-window-start window start t)
             (set-window-point window point)))
         (show (buffer)
           (when (and (window-live-p window) (buffer-live-p buffer)
                      (not (window-dedicated-p window)))
             (set-window-buffer window buffer)))
         (show-text (item text generation)
           (when (and (eq generation token) (eq item current))
             (unless (buffer-live-p scratch)
               (setq scratch (generate-new-buffer " *ivy-rexel-preview*")))
             (with-current-buffer scratch
               (let ((inhibit-read-only t))
                 (erase-buffer) (insert text) (goto-char (point-max)))
               (setq buffer-read-only t))
             (show scratch)
             (when (window-live-p window)
               (set-window-point window (with-current-buffer scratch (point-max))))))
         (fetch (item)
           (let ((conn (plist-get item :conn)) (sid (plist-get item :sid))
                 (generation token))
             (push (cons item nil) texts)
             (when (rexel--ready-p conn)
               (rexel--request
                conn "session.view" `((session_id . ,sid))
                (lambda (view err)
                  (when (and (eq generation token) (not err))
                    (let* ((tab (or (rexel--active-tab view)
                                    (seq-find #'identity (alist-get 'windows view))))
                           (bid (and tab (rexel--tab-block tab))))
                      (when bid
                        (ivy-rexel--block-text
                         conn sid bid
                         (lambda (text)
                           (when (eq generation token)
                             (setcdr (assq item texts) text)
                             (show-text item text generation)))))))))))))
      (lambda (action &optional item)
        (pcase action
          ('exit
           (setq token nil current nil)
           (restore)
           (when (buffer-live-p scratch) (kill-buffer scratch))
           (setq scratch nil texts nil))
          ('preview
           (when ivy-rexel-preview
             (unless token
               (setq window (or (minibuffer-selected-window) (selected-window))
                     original (window-buffer window) start (window-start window)
                     point (window-point window) token (list t)))
             (unless (eq current item)
               (restore)
               (setq current item)
               (pcase (plist-get item :kind)
                 ('buffer (show (plist-get item :buffer)))
                 ('session
                  (let ((cached (assq item texts)))
                    (cond ((cdr cached) (show-text item (cdr cached) token))
                          ((not cached) (fetch item)))))
                 ('choice
                  (pcase (plist-get item :choice)
                    (`(block . ,bid)
                     (show (gethash bid (rexel--conn-blocks (plist-get item :conn)))))
                    (`(tab . ,tab)
                     (when (and (window-live-p window)
                                (not (window-dedicated-p window)))
                       (let ((layout (rexel--tab-windows tab))
                             (before (window-list (window-frame window) 'no-mini)))
                         (when layout
                           (unwind-protect
                               (rexel--show-layout
                                (plist-get item :conn) (plist-get item :sid) layout
                                (rexel--view-terminal-blocks (plist-get item :view)) window)
                             (setq created
                                   (seq-difference
                                    (window-list (window-frame window) 'no-mini)
                                    before))))))))))))))))))

(defun ivy-rexel--session (item &optional offline)
  "Return ITEM's (CONN . SID), requiring a live connection unless OFFLINE."
  (let ((conn (plist-get item :conn)) (sid (plist-get item :sid)))
    (unless (and conn sid) (user-error "Select a Rex terminal or session"))
    (unless (or offline (rexel--ready-p conn))
      (user-error "The Rex server is disconnected"))
    (cons conn sid)))

(defun ivy-rexel--session-request (item method &optional params)
  "Call METHOD with PARAMS for ITEM, refreshing server access first."
  (pcase-let ((`(,conn . ,sid) (ivy-rexel--session item)))
    (apply #'rexel--request conn
           `(,@ivy-rexel--attach-all
             ,(lambda (_result err)
                (if err (message "Rex: %s" (rexel--error-string err))
                  (rexel--request conn method `((session_id . ,sid) ,@params))))))))

(defun ivy-rexel--open (item)
  "Show ITEM's buffer or attach its session."
  (pcase (plist-get item :kind)
    ('buffer
     (let ((buffer (plist-get item :buffer)))
       (unless (buffer-live-p buffer) (user-error "The terminal buffer was closed"))
       (pop-to-buffer buffer rexel--same-window)))
    ('session
     (ghostel-ensure-module)
     (pcase-let ((`(,conn . ,sid) (ivy-rexel--session item)))
       (rexel--with-session
        conn sid (lambda (view)
                   (rexel--show-attached conn sid view rexel-attach-display)))))
    ('new (funcall (plist-get item :action)))))

(defun ivy-rexel--detach (item)
  "Detach ITEM's session, leaving its programs running."
  (pcase-let ((`(,conn . ,sid) (ivy-rexel--session item t)))
    (unless (assoc sid (rexel--conn-sessions conn))
      (user-error "The session is not attached"))
    (when (rexel--ready-p conn)
      (rexel--request conn "session.detach" `((session_id . ,sid))))
    (rexel--forget-session conn sid)))

(defun ivy-rexel--rename (item)
  "Read a new label for ITEM's session."
  (ivy-rexel--session item)
  (ivy-rexel--session-request
   item "session.set_label"
   `((label . ,(read-string (format "New label for %s: " (plist-get item :name)))))))

(defun ivy-rexel--destroy (item)
  "Confirm and destroy ITEM's session and its programs."
  (ivy-rexel--session item)
  (when (yes-or-no-p (format "Destroy Rex session %s and its programs? "
                            (or (plist-get item :group) (plist-get item :name))))
    (ivy-rexel--session-request item "session.destroy")))

(defun ivy-rexel--close-block (item)
  "Close ITEM's Rex block using Rexel's confirmation."
  (let ((buffer (plist-get item :buffer)))
    (unless (and (buffer-live-p buffer) (rexel-block-p buffer))
      (user-error "Select a Rex terminal buffer"))
    (with-current-buffer buffer (call-interactively #'rexel-close-block))))

(defun ivy-rexel--read (prompt items new-tab caller &optional directory)
  "Read ITEMS with previews and actions; NEW-TAB handles unmatched input.
CALLER identifies the Ivy picker.  DIRECTORY is retained for actions and resume."
  (let* ((candidates (ivy-rexel--candidates items))
         (directory (or directory default-directory))
         (preview (ivy-rexel--preview-state))
         (resolve (lambda (candidate)
                    (cdr (if (consp candidate) candidate
                           (assoc candidate candidates)))))
         (wrap (lambda (function)
                 (lambda (candidate)
                   (funcall preview 'exit)
                   (let ((default-directory directory))
                     (funcall function (funcall resolve candidate)))))))
    (ivy-read
     prompt candidates :sort nil :require-match nil :history 'ivy-rexel--history
     :caller caller
     :update-fn (lambda ()
                  (funcall preview 'preview (funcall resolve (ivy-state-current ivy-last))))
     :unwind (lambda () (funcall preview 'exit))
     :action
     `(1
       ("o" ,(lambda (candidate)
                (let ((item (funcall resolve candidate)))
                  ;; Ivy's calling mode must remain a preview, even on New.
                  (if (active-minibuffer-window)
                      (funcall preview 'preview item)
                    (funcall preview 'exit)
                    (let ((default-directory directory))
                      (cond (item (ivy-rexel--open item))
                            ((and (stringp candidate)
                                  (not (string-empty-p (string-trim candidate))))
                             (funcall new-tab (string-trim candidate)))
                            (t (user-error "Enter a tab label"))))))) "open / attach")
       ("d" ,(funcall wrap #'ivy-rexel--detach) "detach session")
       ("r" ,(funcall wrap #'ivy-rexel--rename) "rename session")
       ("x" ,(funcall wrap #'ivy-rexel--close-block) "close block")
       ("k" ,(funcall wrap #'ivy-rexel--destroy) "destroy session")))))

;;;###autoload
(defun ivy-rexel (&optional arg)
  "Pick Rex terminals and sessions, with previews and M-o actions.
Unmatched input creates a named tab.  With ARG, call `rexel' directly."
  (interactive "P")
  (if arg (rexel arg)
    (ghostel-ensure-module)
    (let* ((directory default-directory)
           (label (rexel--default-session))
           (conns (seq-filter #'rexel--ready-p rexel--conns))
           (pick
            (lambda (sessions)
              (rexel--prompt-later
               (lambda ()
                 (let* ((blocks (ivy-rexel--block-items))
                        (preferred (seq-filter
                                    (lambda (item)
                                      (and (equal (plist-get item :group) label)
                                           (null (rexel--conn-host
                                                  (plist-get item :conn)))))
                                    (seq-filter (lambda (i) (plist-get i :conn)) blocks)))
                        (items (append preferred (seq-difference blocks preferred #'eq)
                                       (seq-remove
                                        (lambda (i) (ivy-rexel--shown-p
                                                     (plist-get i :conn) (plist-get i :sid)))
                                        sessions)
                                       (list (list :kind 'new :name "New Rex tab"
                                                   :action (lambda () (rexel t)))
                                             (list :kind 'new :name "New Rex session"
                                                   :action #'rexel-new-session)))))
                   (ivy-rexel--read
                    "Rex terminal or session: " items
                    (lambda (name) (rexel--open-session label t name))
                    'ivy-rexel directory)))))))
      (if conns (ivy-rexel--list-sessions conns pick)
        (rexel--connect (rexel--read-host)
                        (lambda (conn) (ivy-rexel--list-sessions (list conn) pick)))))))

;;;###autoload
(defun ivy-rexel-project (&optional arg)
  "Pick terminals of the current project's Rex session, with previews.
Unmatched input creates a named tab.  With ARG, call `rexel-project'."
  (interactive "P")
  (if arg (rexel-project arg)
    (ghostel-ensure-module)
    (let* ((project (project-current t)) (root (project-root project)))
      (rexel-project--with-session
       project
       (lambda (conn sid label)
         (let ((pick
                (lambda (&rest _)
                  (rexel--prompt-later
                   (lambda ()
                     (ivy-rexel--read
                      "Project Rex terminal: "
                      (append (ivy-rexel--block-items conn sid root)
                              (list (list :kind 'new :name "New Rex tab"
                                          :action (lambda () (rexel--open-session label t)))))
                      (lambda (name) (rexel--open-session label t name))
                      'ivy-rexel-project root))))))
           (if (and sid (not (assoc sid (rexel--conn-sessions conn))))
               (rexel--attach conn sid pick)
             (funcall pick))))))))

(defun ivy-rexel--read-choice (prompt choices conn sid view)
  "Read Rexel CHOICES with previews, returning the original choice value."
  (let* ((items (mapcar (lambda (pair)
                          (cons (car pair)
                                (list :kind 'choice :choice (cdr pair)
                                      :conn conn :sid sid :view view)))
                        choices))
         (preview (ivy-rexel--preview-state)))
    (cdr (assoc
          (ivy-read prompt items :require-match t :sort nil :caller 'ivy-rexel-tab
              :preselect (caar choices)
              :update-fn (lambda ()
                           (funcall preview 'preview
                                    (cdr (assoc (ivy-state-current ivy-last) items))))
              :unwind (lambda () (funcall preview 'exit))
              :action #'identity)
          choices))))

;;;###autoload
(defun ivy-rexel-tab ()
  "Choose a tab, preview its layout, then apply it to the frame."
  (interactive)
  (let ((rexel-read-choice-function #'ivy-rexel--read-choice))
    ;; The request is asynchronous, so bind again inside its callback.
    (pcase-let ((`(,conn . ,sid) (rexel--read-session)))
      (rexel--with-view
       conn sid
       (lambda (view)
         (rexel--prompt-later
          (lambda ()
            (let* ((rexel-read-choice-function #'ivy-rexel--read-choice)
                   (tab (rexel--read-tab conn sid view)))
              (rexel--tab-again conn sid (alist-get 'window_id tab)
                                (apply-partially #'rexel--layout-windows conn sid))))))))))

(defun ivy-rexel-buffer-action (candidate)
  "Offer Rex operations for buffer CANDIDATE in an Ivy buffer picker."
  (let* ((name (if (consp candidate) (car candidate) candidate))
         (buffer (get-buffer name))
         (item (and buffer (rexel-block-p buffer)
                    (list :buffer buffer :conn (buffer-local-value 'rexel--conn buffer)
                          :sid (rexel-session-id buffer) :name name)))
         (actions (append (list (cons "Browse Rex terminals and sessions" #'ivy-rexel))
                          (when item
                            (list (cons "Detach session" (lambda () (ivy-rexel--detach item)))
                                  (cons "Rename session" (lambda () (ivy-rexel--rename item)))
                                  (cons "Close block" (lambda () (ivy-rexel--close-block item))))))))
    (ivy-read "Rex action: " actions :require-match t :sort nil
              :action (lambda (pair) (funcall (cdr pair))) :caller 'ivy-rexel-buffer-action)))

(defvar ivy-rexel--saved-choice nil)
(defvar ivy-rexel--installed nil)
(defvar ivy-rexel--added-actions nil)
(defconst ivy-rexel--buffer-callers
  '(ivy-switch-buffer ivy-switch-buffer-other-window counsel-switch-buffer
    +ivy/switch-workspace-buffer +ivy/switch-workspace-buffer-other-window
    +ivy/switch-buffer +ivy/switch-buffer-other-window))

;;;###autoload
(define-minor-mode ivy-rexel-mode
  "Use Ivy previews for Rexel prompts and add M-o R to buffer pickers."
  :global t :group 'ivy-rexel
  (if ivy-rexel-mode
      (unless ivy-rexel--installed
        (setq ivy-rexel--saved-choice rexel-read-choice-function
              rexel-read-choice-function #'ivy-rexel--read-choice
              ivy-rexel--installed t)
        (dolist (caller ivy-rexel--buffer-callers)
          (unless (assoc "R" (plist-get ivy--actions-list caller))
            (let ((action (list "R" #'ivy-rexel-buffer-action "Rex actions")))
              (ivy-add-actions caller (list action))
              (push (cons caller action) ivy-rexel--added-actions)))))
    (when ivy-rexel--installed
      (when (eq rexel-read-choice-function #'ivy-rexel--read-choice)
        (setq rexel-read-choice-function ivy-rexel--saved-choice))
      (pcase-dolist (`(,caller . ,action) ivy-rexel--added-actions)
        (ivy-set-actions caller (delq action (plist-get ivy--actions-list caller))))
      (setq ivy-rexel--installed nil ivy-rexel--added-actions nil))))

(provide 'ivy-rexel)
;;; ivy-rexel.el ends here
