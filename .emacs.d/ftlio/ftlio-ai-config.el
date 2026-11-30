;;; ftlio-ai-config.el --- Personal AI Integrations Config -*- lexical-binding: t; -*-

;; Copyright (C) 2024  Andrew Len

;; Author: Andrew Len <root@andrewlen.com>

;;; Commentary:

;; Trying to integrate misc AI tools in the editor, at least where I currently run to
;; the browser where it's not relevant

;;; Code:

(require 'gptel)

(setopt agent-shell-session-strategy 'prompt
        agent-shell-session-restore-verbosity 'first-last
        agent-shell-header-style 'graphical)

;; Keep the agent picker, but land on Claude Code as the default choice.
;; A bare symbol here would skip the prompt entirely; the cons cell preselects.
(setopt agent-shell-preferred-agent-config '(preselect . claude-code))

;; Activity groups are runs of consecutive tool calls and thoughts under one
;; collapsible header, labelled descriptively ("Ran 3 commands, read a file").
;; `latest' expands whichever group the agent is currently working in and
;; collapses it once the agent moves on, so thinking is readable as it streams
;; without the transcript growing unbounded.  Use t to keep every group open.
(setopt agent-shell-activity-group-expand-by-default 'latest)

;; Thought sections within an expanded group are unfolded rather than needing
;; a second RET.
(setopt agent-shell-thought-process-expand-by-default t)

;; Workaround: font-get :size returns 0 for some fonts on macOS,
;; causing agent-shell header text to render at font-size 0 (invisible).
(with-eval-after-load 'agent-shell
  (advice-add 'agent-shell--make-header-model :filter-return
              (lambda (model)
                (when (and model (zerop (or (map-elt model :font-size) 0)))
                  (map-put! model :font-size (frame-char-height)))
                model)))

;; A MAX_THINKING_TOKENS override used to live here, to work around thought
;; blocks arriving empty.  agent-shell now requests summarized thinking itself
;; via :session-meta, so it is no longer needed; use C-c C-t
;; (`agent-shell-set-session-thought-level') to change effort per session.

;;; agent-shell-hq -- managing several shells at once.

;; Installed from git; see ftlio-ai-packages.el.
;; Two of its three modules are useful here, and both entry points are
;; autoloaded, so nothing needs requiring at startup:
;;
;;   M-x agent-shell-hq-peek   posframe overlay listing every agent-shell
;;                             buffer; n/p previews each one in place, RET
;;                             selects, q restores.  No window rearrangement.
;;   M-x agent-shell-hq-label  retitles the current shell by sending its last
;;                             `agent-shell-hq-label-context-chars' to
;;                             `agent-shell-hq-label-command' -- which is
;;                             claude with haiku by default.
;;
;;   M-x agent-shell-hq-toggle sidebar of shells grouped by project, with
;;                             live preview in the main window.
;;
;; Further down, both listings are given badges for each shell's agent, model,
;; thought level and profile, and each shell's sub-agents under it; and shells
;; are named after their session's title, so a label lasts only until that
;; next changes.
;;
;; agent-shell-hq-label builds its process without a `:stderr' argument, so
;; Emacs merges the command's standard error into the filter that collects the
;; title -- any warning the CLI prints becomes the buffer name.  Wrap the call
;; so stderr is discarded.  `make-process' appends the prompt as the last
;; argument, which lands as $1 here.
;; The trailing pipeline is a hard cap on the title: the model is asked for
;; 3-5 words below but does not always oblige, and an over-long name is what
;; makes several shells hard to tell apart in the first place.
(setopt agent-shell-hq-label-command
        '("bash" "-c"
          "claude -p --model haiku \"$1\" 2>/dev/null | tr '\\n' ' ' | awk '{NF=(NF>5?5:NF); print}'"
          "hq-label"))

;; Default asks for 8-10 words, which is too long for a buffer name.
(setopt agent-shell-hq-label-prompt
        "Reply with ONLY a terse 3-5 word title for this conversation, \
lowercase, no punctuation:\n\n%s")

;; Note that agent-shell-hq-toggle does `(persp-mode 1)' on first use and
;; never turns it back off -- toggling off only switches perspective.  So one
;; invocation leaves persp-mode running for the session, giving Emacs a second
;; buffer-scoping system alongside tabspaces.  If the two start disagreeing
;; about which buffers exist, `M-x persp-mode' disables it.

;; Reach the hq commands from inside a shell.  `C-c' followed by a plain
;; letter is the space Emacs reserves for users, so nothing agent-shell adds
;; later can collide; `C-c C-<letter>' is the major mode's to claim, and the
;; mnemonic choice there is taken anyway -- C-c C-p is comint-previous-prompt.
(with-eval-after-load 'agent-shell
  (defvar-keymap ftlio/agent-shell-hq-map
    :doc "agent-shell-hq commands, under C-c h in an agent shell."
    "p" #'agent-shell-hq-peek
    "t" #'agent-shell-hq-toggle
    "l" #'agent-shell-hq-label)
  (keymap-set agent-shell-mode-map "C-c h" ftlio/agent-shell-hq-map))

;; Never let persp-mode save an agent-shell buffer.  Its default save function
;; records (name, file-name, major-mode); a shell has no file, so on restore
;; persp calls `get-buffer-create' and then the major mode on an empty buffer.
;; `agent-shell-mode' does not survive that -- it fails with (void-function
;; keymap) during `persp-load-state-from-file', which runs from a timer at
;; startup and so breaks the session before you can intervene.  The saved names
;; also collide with real shells, pushing them to "(1)".  Sessions are resumed
;; by id (agent-shell's picker, or `ftlio/agent-shell-restore-sessions' below),
;; never by restoring a buffer, so there is nothing to lose here.
(with-eval-after-load 'persp-mode
  (add-to-list 'persp-filter-save-buffers-functions
               (lambda (buffer)
                 (eq 'agent-shell-mode
                     (buffer-local-value 'major-mode buffer)))))

;;; Agent, model, thought level and profile on each hq row.

(defun ftlio/agent-shell--model-shorthand (name)
  "Shorten NAME, a model's display name or id, to an initial and a version.
\"Fable 5.2\" and \"claude-fable-5-2\" give \"F5.2\", \"5.2 Codex\" gives
\"C5.2\", and a name with no version, such as \"opus[1m]\", just \"O\"."
  (let ((name (thread-last
                name
                (replace-regexp-in-string "[[(][^])]*[])]" "")
                file-name-nondirectory
                downcase
                ;; The agent badge already says whose model it is.
                (replace-regexp-in-string "\\`.*\\(?:claude\\|gpt\\)[-. ]" ""))))
    (concat
     (and (string-match "[a-z]" name)
          (upcase (match-string 0 name)))
     ;; At most two digits each, so that the date ending an id such as
     ;; claude-haiku-4-5-20251001 is not read as a version.
     (and (string-match
           (concat "\\(?:\\`\\|[^0-9]\\)\\([0-9][0-9]?\\)"
                   "\\(?:[-.]\\([0-9][0-9]?\\)\\)?\\(?:[^0-9]\\|\\'\\)")
           name)
          (concat (match-string 1 name)
                  (and (match-string 2 name)
                       (concat "." (match-string 2 name))))))))

(defun ftlio/agent-shell--badges (agent model thought profile)
  "Return hq badges such as \"[C F5.2][Hi][P]\".
AGENT is the agent's initial.  MODEL is the model's display name or id,
THOUGHT the id of its thought level and PROFILE the Claude profile, a
symbol; a badge is left out when its value is nil, and the thought badge
also when the agent says it is using its default."
  (concat
   "[" agent (and model (concat " " (ftlio/agent-shell--model-shorthand model))) "]"
   (unless (member thought '(nil "default"))
     (format "[%s]"
             (or (cdr (assoc thought '(("minimal" . "Min") ("low" . "Lo")
                                       ("medium" . "M") ("high" . "Hi")
                                       ("xhigh" . "XHi") ("max" . "MAX")
                                       ("ultra" . "ULTRA"))))
                 (capitalize thought))))
   (and profile
        (format "[%s]" (upcase (substring (symbol-name profile) 0 1))))))

(defun ftlio/agent-shell-badges (buffer)
  "Return the hq badges of the agent shell, or the sub-agent, in BUFFER."
  (if (buffer-local-value 'ftlio/subagent-status buffer)
      ;; Only Claude Code has sub-agents, and one runs under its shell's
      ;; profile, which the row above it shows.
      (ftlio/agent-shell--badges
       "C"
       (buffer-local-value 'ftlio/subagent-model buffer)
       (buffer-local-value 'ftlio/subagent-effort buffer)
       nil)
    (let* ((state (buffer-local-value 'agent-shell--state buffer))
           (config (map-elt state :agent-config))
           (id (agent-shell--current-model-id state))
           (model (seq-find (lambda (model) (equal (map-elt model :model-id) id))
                            (agent-shell--get-available-models state))))
      (ftlio/agent-shell--badges
       ;; Claude and Codex would both be C.
       (if (eq (map-elt config :identifier) 'codex)
           "X"
         (upcase (substring (map-elt config :buffer-name) 0 1)))
       ;; claude-agent-acp calls its "default" entry "Default (recommended)"
       ;; and names the model that stands for in the description.
       (or (and (equal id "default") (map-elt model :description))
           (map-elt model :name)
           id)
       (agent-shell--current-thought-level-id state)
       (ftlio/agent-shell--profile buffer)))))

;;; Sub-agents nested under their shell in hq.

;; hq lists `agent-shell-buffers' and nothing else.  The buffers of a shell's
;; sub-agents (ftlio-ai-subagents-config.el) are added after it in the
;; per-project lists both of hq's views are drawn from, so it lists, navigates
;; and previews them the way it does shells.

(require 'ftlio-ai-subagents-config)

(defun ftlio/agent-shell-hq--subagent-state (buffer)
  "Return hq's state for the sub-agent in BUFFER, or nil for any other buffer."
  (pcase (and (buffer-live-p buffer)
              (buffer-local-value 'ftlio/subagent-status buffer))
    ('running 'busy)
    ('finished 'idle)
    ('failed 'dead)))

(defun ftlio/agent-shell-hq--unlisted (shell)
  "Return the sub-agents of SHELL that hq leaves out.
A workflow can start dozens, so of those no longer running only the
three most recently started are listed."
  (butlast (seq-remove (lambda (subagent)
                         (eq (buffer-local-value 'ftlio/subagent-status subagent)
                             'running))
                       (ftlio/subagents shell))
           3))

(defun ftlio/agent-shell-hq--listed (shell)
  "Return the sub-agents of SHELL that hq lists, oldest first."
  (seq-difference (ftlio/subagents shell) (ftlio/agent-shell-hq--unlisted shell)))

(defun ftlio/agent-shell-hq--with-subagents (groups)
  "Put each shell's sub-agents after it in GROUPS, hq's (ROOT NAME BUFFERS) list."
  (mapcar (pcase-lambda (`(,root ,name ,buffers))
            (list root name
                  (mapcan (lambda (shell)
                            (cons shell (ftlio/agent-shell-hq--listed shell)))
                          buffers)))
          groups))

;; hq builds its rows inline in the two render functions and has no format
;; hook, so the rows are touched up once rendered.  Each row carries a text
;; property naming its buffer, which is also how hq finds the row to highlight
;; or click, so everything added carries it too.
(defun ftlio/agent-shell-hq--annotate (listing property width)
  "Append its badges to each row of the hq buffer LISTING.
A sub-agent's row is also indented under its shell's and given the
sub-agent's label, and a shell's says how many sub-agents are not listed.
PROPERTY is the text property whose value is a row's buffer.  Names are
cut short for rows to fit in WIDTH, the width of LISTING's window."
  (with-current-buffer listing
    ;; hq pads its footer to the bottom of the window by counting lines, so a
    ;; row that wrapped would push it out of sight.
    (setq truncate-lines t)
    (save-excursion
      (let ((inhibit-read-only t))
        (goto-char (point-min))
        (while (not (eobp))
          (when-let* ((buffer (get-text-property (point) property)))
            (when (buffer-local-value 'ftlio/subagent-status buffer)
              ;; hq has written the row as a shell's, under the buffer's name.
              (insert (propertize "   " property buffer))
              (search-forward (buffer-name buffer) (line-end-position))
              (replace-match (propertize (buffer-local-value 'ftlio/subagent-label
                                                             buffer)
                                         property buffer)
                             t t))
            (let* ((unlisted (ftlio/agent-shell-hq--unlisted buffer))
                   (tail (concat (when unlisted (format " +%d" (length unlisted)))
                                 " " (ftlio/agent-shell-badges buffer)))
                   (start (line-beginning-position))
                   (row (buffer-substring-no-properties start (line-end-position)))
                   ;; The window's fringes and divider take some of its width,
                   ;; and the icon is wider than the one character it counts as.
                   (room (- width 8 (string-width tail))))
              (end-of-line)
              (when (> (string-width row) room)
                (delete-region (+ start (length (truncate-string-to-width
                                                 row (1- room))))
                               (point))
                (insert-and-inherit "…"))
              (insert (propertize tail 'face 'shadow property buffer))))
          (forward-line 1))))))

(with-eval-after-load 'agent-shell-hq-peek
  (advice-add 'agent-shell-hq-peek--grouped-buffers :filter-return
              #'ftlio/agent-shell-hq--with-subagents)
  ;; hq asks shell-maker whether a buffer is busy, which signals an error
  ;; anywhere but in a shell.
  (advice-add 'agent-shell-hq-peek--buffer-state :before-until
              #'ftlio/agent-shell-hq--subagent-state)
  (advice-add 'agent-shell-hq-peek--render :after
              (lambda (_groups)
                (ftlio/agent-shell-hq--annotate agent-shell-hq-peek--buffer-name
                                                'agent-shell-hq-peek-buffer
                                                agent-shell-hq-peek-width))))

(with-eval-after-load 'agent-shell-hq-toggle
  (advice-add 'agent-shell-hq-toggle--render :after
              (lambda ()
                (ftlio/agent-shell-hq--annotate agent-shell-hq-toggle--sidebar-name
                                                'agent-shell-hq-toggle-buffer
                                                agent-shell-hq-toggle-sidebar-width)))
  ;; The sidebar redraws every two seconds, but only if this snapshot of each
  ;; shell's busy/idle state has changed; put the rest of what its rows show
  ;; in it, so that a new name, model, thought level or sub-agent counts.
  (advice-add 'agent-shell-hq-toggle--capture-states :filter-return
              (lambda (states)
                (mapcar (lambda (state)
                          (let ((shell (car state)))
                            (list state
                                  (buffer-name shell)
                                  (ftlio/agent-shell-badges shell)
                                  (length (ftlio/agent-shell-hq--unlisted shell))
                                  (mapcar (lambda (subagent)
                                            (list subagent
                                                  (ftlio/agent-shell-hq--subagent-state
                                                   subagent)
                                                  (ftlio/agent-shell-badges subagent)))
                                          (ftlio/agent-shell-hq--listed shell)))))
                        states))))

;; Labelling renames a buffer to a title a model makes up from its text.
;; That is for conversations; a sub-agent already has a label.
(with-eval-after-load 'agent-shell-hq-label
  (advice-add 'agent-shell-hq-label :before-until
              (lambda (&optional buffer)
                (ftlio/agent-shell-hq--subagent-state (or buffer (current-buffer))))))

;; Peek has room for a session title at its longest, a count and the badges;
;; the sidebar, which stays open, cuts titles short.  The defaults are 50 and 52.
(setopt agent-shell-hq-toggle-sidebar-width 67
        agent-shell-hq-peek-width 86)

;;; Claude profiles -- work, personal or Bedrock.

;; Generated by the nix config: points agent-shell at the nix-installed ACP
;; binaries and defines the profiles, matching the claude, claude-personal and
;; claude-bedrock commands.  Plain agent-shell sessions use the default, work;
;; M-x agent-backends-claude changes that, and M-x agent-shell-claude-work,
;; -personal and -bedrock start a session with one regardless.  Absent on
;; machines not managed by nix, hence :noerror.
(load (expand-file-name "lisp/agent-backends" user-emacs-directory) :noerror)

;; C-x p a starts one of these in the current project, and C-x p p then a in
;; another, without visiting it first.
(defun ftlio/project-agent-shell ()
  "Start a Claude shell in the current project, asking for the profile."
  (interactive)
  (pcase (car (read-multiple-choice "Claude profile" '((?w "work")
                                                       (?p "personal")
                                                       (?b "bedrock"))))
    (?w (agent-shell-claude-work))
    (?p (agent-shell-claude-personal))
    (?b (agent-shell-claude-bedrock))))

(when (featurep 'agent-backends)
  (keymap-set project-prefix-map "a" #'ftlio/project-agent-shell)
  (with-eval-after-load 'project
    (add-to-list 'project-switch-commands
                 '(ftlio/project-agent-shell "Agent shell") t)))

(defun ftlio/agent-shell--profile (buffer)
  "Return the Claude profile of the agent shell in BUFFER, or nil.
Nil for another agent's shell, and on a machine without profiles."
  (and (featurep 'agent-backends)
       (agent-backends-profile buffer)))

;;; Shells named after their conversation.

;; A shell starts out named after its agent and project ("Claude Agent @
;; dotfiles"), which the hq badges and project headings already say.  The
;; agent gives each session a title a few seconds into the first turn, and
;; again when one is resumed, so the buffer takes that instead.

(defun ftlio/agent-shell--name-after-title (event)
  "Rename this shell, and its viewport, after the session title in EVENT."
  (let ((shell (current-buffer))
        ;; A viewport finds its shell by name, so it has to follow.
        (viewport (agent-shell-viewport--buffer :shell-buffer (current-buffer)
                                                :existing-only t)))
    (shell-maker-set-buffer-name
     shell
     ;; Until the agent supplies a title, agent-shell uses the whole of the
     ;; first prompt as one.
     (truncate-string-to-width
      (string-clean-whitespace (map-nested-elt event '(:data :title)))
      50 nil nil t))
    (when viewport
      (with-current-buffer viewport
        (rename-buffer (concat (buffer-name shell) agent-shell-viewport--suffix)
                       t)))))

(defun ftlio/agent-shell--follow-title ()
  "Keep the shell in this buffer named after its session's title."
  (agent-shell-subscribe-to
   :shell-buffer (current-buffer) :event 'session-title-changed
   :on-event #'ftlio/agent-shell--name-after-title))

(add-hook 'agent-shell-mode-hook #'ftlio/agent-shell--follow-title)


;;; Reopening shells after a restart.

;; agent-shell can resume any session by id, but keeps no record of which
;; shells were open.  That is recorded here as shells come and go, so that a
;; crash is covered as well as a clean exit, and
;; M-x ftlio/agent-shell-restore-sessions brings them back.

(defvar agent-shell-cwd-function)
(defvar agent-shell-session-strategy)

(defvar ftlio/agent-shell-sessions-file
  (locate-user-emacs-file "agent-shell-sessions.eld")
  "Where the open agent shells are recorded.")

;; Read now, because the file is rewritten as soon as a new shell starts.
(defvar ftlio/agent-shell--previous-sessions
  (when (file-readable-p ftlio/agent-shell-sessions-file)
    (with-temp-buffer
      (insert-file-contents ftlio/agent-shell-sessions-file)
      (read (current-buffer))))
  "The agent shells that were open when Emacs last exited.")

(defun ftlio/agent-shell--session-ids (buffer)
  "Return the ids of the session in BUFFER and of the one it was asked to resume.
They differ when the session could not be loaded and a new one was
started in its place, and either can be nil."
  (let ((state (buffer-local-value 'agent-shell--state buffer)))
    (list (map-nested-elt state '(:session :id))
          (map-elt state :resume-session-id))))

(defun ftlio/agent-shell--session-entry (buffer)
  "Return what it takes to reopen the session in BUFFER, or nil if it has none."
  (let ((state (buffer-local-value 'agent-shell--state buffer)))
    ;; A shell that is still resuming a session has no session of its own yet.
    (when-let* ((id (seq-find #'identity (ftlio/agent-shell--session-ids buffer))))
      `((:id . ,id)
        (:directory . ,(buffer-local-value 'default-directory buffer))
        (:agent . ,(map-nested-elt state '(:agent-config :identifier)))
        (:config-name . ,(map-nested-elt state '(:agent-config :buffer-name)))
        ;; Claude sessions are stored per profile, so one can only be resumed
        ;; under the profile it was started with.
        (:profile . ,(ftlio/agent-shell--profile buffer))))))

(defun ftlio/agent-shell-save-sessions (&optional closing)
  "Record the open agent shells, other than the one in the buffer CLOSING."
  (let ((entries (delq nil (mapcar #'ftlio/agent-shell--session-entry
                                   (remq closing (agent-shell-buffers)))))
        ;; Written beside the record and renamed over it, so that a write that
        ;; fails part way leaves the old record rather than half of a new one;
        ;; the record is read while Emacs starts.
        (partial (concat ftlio/agent-shell-sessions-file ".tmp"))
        (print-length nil)
        (print-level nil)
        ;; acp binds this while it handles the agent's output, which is where
        ;; most saves are made from.
        (print-circle nil))
    (with-temp-file partial
      (prin1 entries (current-buffer)))
    (rename-file partial ftlio/agent-shell-sessions-file t)))

(defun ftlio/agent-shell--track-session ()
  "Keep the record of open shells current for the shell in this buffer."
  (let ((buffer (current-buffer)))
    ;; Added here rather than at startup, so that an Emacs that never opened a
    ;; shell does not replace the record with an empty one.
    (add-hook 'kill-emacs-hook #'ftlio/agent-shell-save-sessions)
    (agent-shell-subscribe-to
     :shell-buffer buffer :event 'init-finished
     :on-event (lambda (_event) (ftlio/agent-shell-save-sessions)))
    (agent-shell-subscribe-to
     :shell-buffer buffer :event 'clean-up
     :on-event (lambda (_event) (ftlio/agent-shell-save-sessions buffer)))))

(add-hook 'agent-shell-mode-hook #'ftlio/agent-shell--track-session)

(defun ftlio/agent-shell--reopen (entry)
  "Start a shell that resumes the session ENTRY records."
  (let ((directory (map-elt entry :directory))
        (profile (map-elt entry :profile)))
    ;; From a scratch buffer: started from inside a shell, a new shell takes
    ;; that shell's directory whatever the function says.
    (with-temp-buffer
      (let ((agent-shell-cwd-function (lambda () directory))
            ;; Under `prompt' a session that cannot be loaded brings up the
            ;; picker; under `new' it becomes a new session.
            (agent-shell-session-strategy 'new))
        (save-window-excursion
          (if profile
              (agent-backends--start profile (map-elt entry :config-name)
                                     (map-elt entry :id))
            (agent-shell-start
             :config (agent-shell--resolve-config-designator (map-elt entry :agent))
             :session-id (map-elt entry :id))))))))

(defun ftlio/agent-shell-restore-sessions ()
  "Reopen the agent shells that were open when Emacs last exited.
Each resumes its session in its old directory.  Sessions that are
already open are left alone, and one that cannot be reopened is
reported in *Messages* without stopping the rest.

Run it before Emacs next exits: the record is replaced as soon as a
shell starts, and this list is then kept only in memory."
  (interactive)
  (require 'agent-shell)
  (let ((open (mapcan #'ftlio/agent-shell--session-ids (agent-shell-buffers)))
        (reopened 0)
        (failed 0))
    (dolist (entry ftlio/agent-shell--previous-sessions)
      (unless (member (map-elt entry :id) open)
        ;; A removed worktree, a locked Keychain or a missing agent stops one
        ;; shell, and would otherwise stop every one after it, each time.
        (condition-case err
            (progn (ftlio/agent-shell--reopen entry)
                   (setq reopened (1+ reopened)))
          (error
           (setq failed (1+ failed))
           (message "Not reopening the session in %s: %s"
                    (map-elt entry :directory) (error-message-string err))))))
    (message "Reopened %d agent shells%s" reopened
             (if (zerop failed) "" (format "; %d failed, see *Messages*" failed)))))

(provide 'ftlio-ai-config)

;;; ftlio-ai-config.el ends here
