;; MeritGrant - Merit-based selection rounds for scholarships, fellowships,
;; and student financial-aid disbursements on the Stacks blockchain.
;;
;; Flow:
;;   1. Contract owner creates a grant round with a funding pool, deadline,
;;      max score, and maximum number of awards.
;;   2. Applicants submit applications (one per round).
;;   3. Authorized reviewers score each application.
;;   4. Once the round deadline passes, the owner finalizes the round, which
;;      ranks applicants by their average score and marks the top N as winners.
;;   5. Winners call claim-award to pull their STX disbursement.

;; ---------------------------------------------------------------------------
;; Constants
;; ---------------------------------------------------------------------------

(define-constant CONTRACT-OWNER tx-sender)

(define-constant ERR-NOT-OWNER             (err u100))
(define-constant ERR-NOT-REVIEWER          (err u101))
(define-constant ERR-ROUND-NOT-FOUND       (err u102))
(define-constant ERR-ROUND-CLOSED          (err u103))
(define-constant ERR-ROUND-STILL-OPEN      (err u104))
(define-constant ERR-ROUND-FINALIZED       (err u105))
(define-constant ERR-ROUND-NOT-FINALIZED   (err u106))
(define-constant ERR-ALREADY-APPLIED       (err u107))
(define-constant ERR-APP-NOT-FOUND         (err u108))
(define-constant ERR-ALREADY-SCORED        (err u109))
(define-constant ERR-INVALID-SCORE         (err u110))
(define-constant ERR-NOT-A-WINNER          (err u111))
(define-constant ERR-ALREADY-CLAIMED       (err u112))
(define-constant ERR-INSUFFICIENT-FUNDS    (err u113))
(define-constant ERR-INVALID-PARAMS        (err u114))
(define-constant ERR-TRANSFER-FAILED       (err u115))
(define-constant ERR-MAX-REVIEWERS         (err u116))
(define-constant ERR-ALREADY-REVIEWER      (err u117))
(define-constant ERR-REVIEWER-NOT-FOUND    (err u118))

;; Individual review scores must be in [0, MAX-RAW-SCORE].
(define-constant MAX-RAW-SCORE u100)

;; Maximum reviewers per round (keeps on-chain reviewer list manageable).
(define-constant MAX-REVIEWERS u20)

;; Maximum applicants tracked per round.
(define-constant MAX-APPLICANTS u200)

;; ---------------------------------------------------------------------------
;; Data vars
;; ---------------------------------------------------------------------------

;; Monotonically increasing round identifier.
(define-data-var next-round-id uint u1)

;; ---------------------------------------------------------------------------
;; Data maps
;; ---------------------------------------------------------------------------

;; Core round metadata.
(define-map rounds
  { round-id: uint }
  {
    name:                  (string-ascii 64),
    grant-type:            (string-ascii 32),  ;; e.g. "scholarship", "fellowship", "aid"
    pool-ustx:             uint,               ;; total STX (in micro-STX) available
    award-per-winner-ustx: uint,               ;; micro-STX per winner
    max-awards:            uint,               ;; how many winners to select
    max-score:             uint,               ;; maximum possible average score
    deadline-block:        uint,               ;; applications close at this block height
    finalized:             bool,
    winner-count:          uint,               ;; set during finalization
    creator:               principal
  }
)

;; Per-round applicant count.
(define-map round-applicant-count { round-id: uint } { count: uint })

;; Per-round applicant index for iteration.
(define-map round-applicant-index
  { round-id: uint, index: uint }
  { applicant: principal }
)

;; Application record.
(define-map applications
  { round-id: uint, applicant: principal }
  {
    statement:    (string-ascii 256),
    score-total:  uint,   ;; running sum of reviewer scores
    review-count: uint,   ;; number of reviews received
    is-winner:    bool,
    claimed:      bool
  }
)

;; Prevent double-scoring by the same reviewer on the same applicant.
(define-map review-submitted
  { round-id: uint, applicant: principal, reviewer: principal }
  { submitted: bool }
)

;; Per-round reviewer count.
(define-map round-reviewer-count { round-id: uint } { count: uint })

;; Per-round reviewer index for enumeration.
(define-map round-reviewer-index
  { round-id: uint, index: uint }
  { reviewer: principal }
)

;; Fast membership test for reviewers.
(define-map round-reviewer-set
  { round-id: uint, reviewer: principal }
  { active: bool }
)

;; ---------------------------------------------------------------------------
;; Private helpers
;; ---------------------------------------------------------------------------

(define-private (is-owner)
  (is-eq tx-sender CONTRACT-OWNER)
)

(define-private (round-exists (round-id uint))
  (is-some (map-get? rounds { round-id: round-id }))
)

(define-private (is-round-open (round-id uint))
  (match (map-get? rounds { round-id: round-id })
    round (and
            (not (get finalized round))
            (<= stacks-block-height (get deadline-block round)))
    false
  )
)

(define-private (is-authorized-reviewer (round-id uint) (reviewer principal))
  (match (map-get? round-reviewer-set { round-id: round-id, reviewer: reviewer })
    entry (get active entry)
    false
  )
)

(define-private (get-applicant-count (round-id uint))
  (match (map-get? round-applicant-count { round-id: round-id })
    rec (get count rec)
    u0
  )
)

(define-private (get-reviewer-count (round-id uint))
  (match (map-get? round-reviewer-count { round-id: round-id })
    rec (get count rec)
    u0
  )
)

;; Integer division that returns u0 when divisor is zero.
(define-private (safe-div (a uint) (b uint))
  (if (is-eq b u0) u0 (/ a b))
)

;; Average score for an application (u0 when no reviews).
(define-private (average-score (round-id uint) (applicant principal))
  (match (map-get? applications { round-id: round-id, applicant: applicant })
    app (safe-div (get score-total app) (get review-count app))
    u0
  )
)

;; Return the smaller of two uints.
(define-private (min-uint (a uint) (b uint))
  (if (<= a b) a b)
)

;; ---------------------------------------------------------------------------
;; Owner: create a grant round
;; ---------------------------------------------------------------------------

;; Parameters:
;;   name              - human-readable round label
;;   grant-type        - "scholarship" | "fellowship" | "aid" | custom string
;;   pool-ustx         - micro-STX deposited from caller to fund awards
;;   award-per-winner  - micro-STX each winner receives
;;   max-awards        - maximum number of winners (<= pool / award-per-winner)
;;   max-score         - display ceiling for scores (e.g. u100)
;;   deadline-block    - stacks block height after which applications close
(define-public (create-round
    (name             (string-ascii 64))
    (grant-type       (string-ascii 32))
    (pool-ustx        uint)
    (award-per-winner uint)
    (max-awards       uint)
    (max-score        uint)
    (deadline-block   uint)
  )
  (begin
    (asserts! (is-owner)                                          ERR-NOT-OWNER)
    (asserts! (> pool-ustx u0)                                    ERR-INVALID-PARAMS)
    (asserts! (> award-per-winner u0)                             ERR-INVALID-PARAMS)
    (asserts! (> max-awards u0)                                   ERR-INVALID-PARAMS)
    (asserts! (> max-score u0)                                    ERR-INVALID-PARAMS)
    (asserts! (> deadline-block stacks-block-height)              ERR-INVALID-PARAMS)
    ;; Pool must cover all declared awards.
    (asserts! (>= pool-ustx (* award-per-winner max-awards))      ERR-INSUFFICIENT-FUNDS)

    (let ((round-id (var-get next-round-id)))
      ;; Transfer funding pool from owner into the contract.
      (try! (stx-transfer? pool-ustx tx-sender (as-contract tx-sender)))

      (map-set rounds { round-id: round-id }
        {
          name:                  name,
          grant-type:            grant-type,
          pool-ustx:             pool-ustx,
          award-per-winner-ustx: award-per-winner,
          max-awards:            max-awards,
          max-score:             max-score,
          deadline-block:        deadline-block,
          finalized:             false,
          winner-count:          u0,
          creator:               tx-sender
        }
      )
      (map-set round-applicant-count { round-id: round-id } { count: u0 })
      (map-set round-reviewer-count  { round-id: round-id } { count: u0 })
      (var-set next-round-id (+ round-id u1))
      (ok round-id)
    )
  )
)

;; ---------------------------------------------------------------------------
;; Owner: reviewer management
;; ---------------------------------------------------------------------------

;; Add an authorized reviewer to an open round.
(define-public (add-reviewer (round-id uint) (reviewer principal))
  (begin
    (asserts! (is-owner)                                          ERR-NOT-OWNER)
    (asserts! (round-exists round-id)                             ERR-ROUND-NOT-FOUND)
    (asserts! (is-round-open round-id)                            ERR-ROUND-CLOSED)
    (asserts! (not (is-authorized-reviewer round-id reviewer))    ERR-ALREADY-REVIEWER)

    (let ((count (get-reviewer-count round-id)))
      (asserts! (< count MAX-REVIEWERS)                           ERR-MAX-REVIEWERS)
      (map-set round-reviewer-index
        { round-id: round-id, index: count }
        { reviewer: reviewer }
      )
      (map-set round-reviewer-count { round-id: round-id } { count: (+ count u1) })
      (map-set round-reviewer-set
        { round-id: round-id, reviewer: reviewer }
        { active: true }
      )
      (ok true)
    )
  )
)

;; Deactivate a reviewer so they can no longer score new applications.
(define-public (remove-reviewer (round-id uint) (reviewer principal))
  (begin
    (asserts! (is-owner)                                          ERR-NOT-OWNER)
    (asserts! (round-exists round-id)                             ERR-ROUND-NOT-FOUND)
    (asserts! (is-authorized-reviewer round-id reviewer)          ERR-REVIEWER-NOT-FOUND)
    (map-set round-reviewer-set
      { round-id: round-id, reviewer: reviewer }
      { active: false }
    )
    (ok true)
  )
)

;; ---------------------------------------------------------------------------
;; Applicant: submit application
;; ---------------------------------------------------------------------------

;; Submit an application to an open round.
;; Each address may submit at most one application per round.
(define-public (apply (round-id uint) (statement (string-ascii 256)))
  (begin
    (asserts! (round-exists round-id)  ERR-ROUND-NOT-FOUND)
    (asserts! (is-round-open round-id) ERR-ROUND-CLOSED)
    (asserts!
      (is-none (map-get? applications { round-id: round-id, applicant: tx-sender }))
      ERR-ALREADY-APPLIED
    )

    (let ((idx (get-applicant-count round-id)))
      (asserts! (< idx MAX-APPLICANTS) ERR-INVALID-PARAMS)
      (map-set round-applicant-index
        { round-id: round-id, index: idx }
        { applicant: tx-sender }
      )
      (map-set round-applicant-count { round-id: round-id } { count: (+ idx u1) })
      (map-set applications
        { round-id: round-id, applicant: tx-sender }
        {
          statement:    statement,
          score-total:  u0,
          review-count: u0,
          is-winner:    false,
          claimed:      false
        }
      )
      (ok true)
    )
  )
)

;; ---------------------------------------------------------------------------
;; Reviewer: score an application
;; ---------------------------------------------------------------------------

;; Score must be in [0, MAX-RAW-SCORE] (0-100).
;; Each reviewer may score a given applicant only once per round.
(define-public (score-application
    (round-id  uint)
    (applicant principal)
    (score     uint)
  )
  (begin
    (asserts! (round-exists round-id)                               ERR-ROUND-NOT-FOUND)
    (asserts! (is-round-open round-id)                              ERR-ROUND-CLOSED)
    (asserts! (is-authorized-reviewer round-id tx-sender)           ERR-NOT-REVIEWER)
    (asserts! (<= score MAX-RAW-SCORE)                              ERR-INVALID-SCORE)
    (asserts!
      (is-some (map-get? applications { round-id: round-id, applicant: applicant }))
      ERR-APP-NOT-FOUND
    )
    (asserts!
      (is-none (map-get? review-submitted
        { round-id: round-id, applicant: applicant, reviewer: tx-sender }))
      ERR-ALREADY-SCORED
    )

    (let ((app (unwrap! (map-get? applications { round-id: round-id, applicant: applicant })
                        ERR-APP-NOT-FOUND)))
      (map-set applications
        { round-id: round-id, applicant: applicant }
        (merge app {
          score-total:  (+ (get score-total  app) score),
          review-count: (+ (get review-count app) u1)
        })
      )
      (map-set review-submitted
        { round-id: round-id, applicant: applicant, reviewer: tx-sender }
        { submitted: true }
      )
      (ok true)
    )
  )
)

;; ---------------------------------------------------------------------------
;; Finalization helpers (fold accumulators)
;; ---------------------------------------------------------------------------

;; Pass 1 accumulator: find the score threshold for the top N applicants.
;; State: { threshold: uint, slots-left: uint, round-id: uint }
;; We fill slots greedily and raise the threshold when a higher score
;; displaces the current minimum in the top-N set.
(define-private (update-threshold-fold
    (idx   uint)
    (state { threshold: uint, slots-left: uint, round-id: uint })
  )
  (let (
      (rid   (get round-id   state))
      (thresh (get threshold  state))
      (slots  (get slots-left state))
      (entry  (map-get? round-applicant-index { round-id: rid, index: idx }))
    )
    (match entry
      rec
        (let ((avg (average-score rid (get applicant rec))))
          (if (> slots u0)
            ;; Open slot: accept any score; lower threshold if needed.
            { threshold:  (if (is-eq slots (get slots-left state)) avg (min-uint thresh avg)),
              slots-left: (- slots u1),
              round-id:   rid }
            ;; No open slot: raise threshold only when avg beats current min.
            (if (> avg thresh)
              { threshold:  avg, slots-left: u0, round-id: rid }
              state
            )
          )
        )
      state
    )
  )
)

;; Pass 2 accumulator: mark winners whose average score >= threshold.
;; State: { threshold: uint, winners-left: uint, round-id: uint }
(define-private (mark-winner-fold
    (idx   uint)
    (state { threshold: uint, winners-left: uint, round-id: uint })
  )
  (let (
      (rid          (get round-id     state))
      (thresh       (get threshold    state))
      (winners-left (get winners-left state))
      (entry        (map-get? round-applicant-index { round-id: rid, index: idx }))
    )
    (if (is-eq winners-left u0)
      state
      (match entry
        rec
          (let (
              (applicant (get applicant rec))
              (avg       (average-score rid applicant))
            )
            (if (>= avg thresh)
              (match (map-get? applications { round-id: rid, applicant: applicant })
                app
                  (begin
                    (map-set applications
                      { round-id: rid, applicant: applicant }
                      (merge app { is-winner: true })
                    )
                    { threshold:    thresh,
                      winners-left: (- winners-left u1),
                      round-id:     rid }
                  )
                state
              )
              state
            )
          )
        state
      )
    )
  )
)

;; ---------------------------------------------------------------------------
;; Owner: finalize round
;; ---------------------------------------------------------------------------

;; Finalize a round after its deadline has passed.
;; Uses a two-pass fold over all applicant indices:
;;   Pass 1 - determine the minimum average score needed to be in the top N.
;;   Pass 2 - mark qualifying applicants as winners (up to max-awards).
;; Ties at the boundary are broken by applicant index (earlier index wins).
(define-public (finalize-round (round-id uint))
  (begin
    (asserts! (is-owner)          ERR-NOT-OWNER)
    (asserts! (round-exists round-id) ERR-ROUND-NOT-FOUND)

    (let ((round (unwrap! (map-get? rounds { round-id: round-id }) ERR-ROUND-NOT-FOUND)))
      (asserts! (not (get finalized round))                    ERR-ROUND-FINALIZED)
      (asserts! (> stacks-block-height (get deadline-block round)) ERR-ROUND-STILL-OPEN)

      (let (
          (n-applicants (get-applicant-count round-id))
          (max-awards   (get max-awards round))
          ;; Static index list covering MAX-APPLICANTS (u200) slots.
          (indices (list
            u0   u1   u2   u3   u4   u5   u6   u7   u8   u9
            u10  u11  u12  u13  u14  u15  u16  u17  u18  u19
            u20  u21  u22  u23  u24  u25  u26  u27  u28  u29
            u30  u31  u32  u33  u34  u35  u36  u37  u38  u39
            u40  u41  u42  u43  u44  u45  u46  u47  u48  u49
            u50  u51  u52  u53  u54  u55  u56  u57  u58  u59
            u60  u61  u62  u63  u64  u65  u66  u67  u68  u69
            u70  u71  u72  u73  u74  u75  u76  u77  u78  u79
            u80  u81  u82  u83  u84  u85  u86  u87  u88  u89
            u90  u91  u92  u93  u94  u95  u96  u97  u98  u99
            u100 u101 u102 u103 u104 u105 u106 u107 u108 u109
            u110 u111 u112 u113 u114 u115 u116 u117 u118 u119
            u120 u121 u122 u123 u124 u125 u126 u127 u128 u129
            u130 u131 u132 u133 u134 u135 u136 u137 u138 u139
            u140 u141 u142 u143 u144 u145 u146 u147 u148 u149
            u150 u151 u152 u153 u154 u155 u156 u157 u158 u159
            u160 u161 u162 u163 u164 u165 u166 u167 u168 u169
            u170 u171 u172 u173 u174 u175 u176 u177 u178 u179
            u180 u181 u182 u183 u184 u185 u186 u187 u188 u189
            u190 u191 u192 u193 u194 u195 u196 u197 u198 u199
          ))
          (effective-awards (min-uint max-awards n-applicants))
          ;; Pass 1: find score threshold.
          (thresh-result
            (fold update-threshold-fold
              indices
              { threshold:  u0,
                slots-left: effective-awards,
                round-id:   round-id }
            )
          )
          (threshold (get threshold thresh-result))
          ;; Pass 2: mark winners.
          (mark-result
            (fold mark-winner-fold
              indices
              { threshold:    threshold,
                winners-left: effective-awards,
                round-id:     round-id }
            )
          )
          (actual-winners (- effective-awards (get winners-left mark-result)))
        )
        (map-set rounds { round-id: round-id }
          (merge round { finalized: true, winner-count: actual-winners })
        )
        (ok actual-winners)
      )
    )
  )
)

;; ---------------------------------------------------------------------------
;; Winner: claim award
;; ---------------------------------------------------------------------------

;; A winner calls this to receive their STX disbursement.
;; Claims are processed individually to avoid a single large transfer.
(define-public (claim-award (round-id uint))
  (begin
    (asserts! (round-exists round-id) ERR-ROUND-NOT-FOUND)

    (let ((round (unwrap! (map-get? rounds { round-id: round-id }) ERR-ROUND-NOT-FOUND)))
      (asserts! (get finalized round) ERR-ROUND-NOT-FINALIZED)

      (let ((app (unwrap!
                   (map-get? applications { round-id: round-id, applicant: tx-sender })
                   ERR-APP-NOT-FOUND)))
        (asserts! (get is-winner app)     ERR-NOT-A-WINNER)
        (asserts! (not (get claimed app)) ERR-ALREADY-CLAIMED)

        (let ((payout (get award-per-winner-ustx round)))
          ;; Mark claimed before transferring to guard against re-entrancy.
          (map-set applications
            { round-id: round-id, applicant: tx-sender }
            (merge app { claimed: true })
          )
          (try! (as-contract (stx-transfer? payout tx-sender tx-sender)))
          (ok payout)
        )
      )
    )
  )
)

;; ---------------------------------------------------------------------------
;; Owner: reclaim unspent pool funds after finalization
;; ---------------------------------------------------------------------------

;; Returns any STX not allocated to winners back to the contract owner.
;; This covers cases where fewer applicants existed than max-awards.
(define-public (reclaim-unspent (round-id uint))
  (begin
    (asserts! (is-owner)              ERR-NOT-OWNER)
    (asserts! (round-exists round-id) ERR-ROUND-NOT-FOUND)

    (let ((round (unwrap! (map-get? rounds { round-id: round-id }) ERR-ROUND-NOT-FOUND)))
      (asserts! (get finalized round) ERR-ROUND-NOT-FINALIZED)

      (let (
          (total-awarded (* (get award-per-winner-ustx round) (get winner-count round)))
          (pool          (get pool-ustx round))
          (unspent       (if (> pool total-awarded) (- pool total-awarded) u0))
        )
        (asserts! (> unspent u0) ERR-INSUFFICIENT-FUNDS)
        ;; Set pool to total-awarded to prevent double-reclaim.
        (map-set rounds { round-id: round-id }
          (merge round { pool-ustx: total-awarded })
        )
        (try! (as-contract (stx-transfer? unspent tx-sender CONTRACT-OWNER)))
        (ok unspent)
      )
    )
  )
)

;; ---------------------------------------------------------------------------
;; Read-only queries
;; ---------------------------------------------------------------------------

;; Get full round details.
(define-read-only (get-round (round-id uint))
  (map-get? rounds { round-id: round-id })
)

;; Get an application record.
(define-read-only (get-application (round-id uint) (applicant principal))
  (map-get? applications { round-id: round-id, applicant: applicant })
)

;; Get the computed average score for an applicant (0 if unreviewed).
(define-read-only (get-average-score (round-id uint) (applicant principal))
  (ok (average-score round-id applicant))
)

;; Check whether a reviewer has already scored a specific applicant.
(define-read-only (has-reviewed (round-id uint) (applicant principal) (reviewer principal))
  (is-some (map-get? review-submitted
    { round-id: round-id, applicant: applicant, reviewer: reviewer }))
)

;; Get the number of applicants in a round.
(define-read-only (get-applicant-count-for-round (round-id uint))
  (get-applicant-count round-id)
)

;; Get the applicant principal at a given index (useful for off-chain enumeration).
(define-read-only (get-applicant-at-index (round-id uint) (index uint))
  (map-get? round-applicant-index { round-id: round-id, index: index })
)

;; Get the number of reviewers in a round.
(define-read-only (get-reviewer-count-for-round (round-id uint))
  (get-reviewer-count round-id)
)

;; Check whether a principal is an active reviewer for a round.
(define-read-only (is-reviewer (round-id uint) (reviewer principal))
  (is-authorized-reviewer round-id reviewer)
)

;; Get the next round ID (equals total rounds created + 1).
(define-read-only (get-next-round-id)
  (var-get next-round-id)
)
