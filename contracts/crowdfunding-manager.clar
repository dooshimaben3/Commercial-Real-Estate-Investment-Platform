;; Crowdfunding Manager Contract
;; Manages property crowdfunding campaigns

;; Constants
(define-constant CONTRACT-OWNER tx-sender)
(define-constant ERR-NOT-AUTHORIZED (err u500))
(define-constant ERR-CAMPAIGN-NOT-FOUND (err u501))
(define-constant ERR-CAMPAIGN-ALREADY-EXISTS (err u502))
(define-constant ERR-INVALID-INPUT (err u503))
(define-constant ERR-CAMPAIGN-ENDED (err u504))
(define-constant ERR-CAMPAIGN-NOT-ENDED (err u505))
(define-constant ERR-GOAL-NOT-REACHED (err u506))
(define-constant ERR-ALREADY-REFUNDED (err u507))
(define-constant ERR-INSUFFICIENT-FUNDS (err u508))

;; Data Variables
(define-data-var next-campaign-id uint u1)
(define-data-var platform-fee-rate uint u250) ;; 2.5% in basis points

;; Data Maps
(define-map crowdfunding-campaigns
  { campaign-id: uint }
  {
    property-id: uint,
    creator: principal,
    funding-goal: uint,
    current-funding: uint,
    minimum-contribution: uint,
    campaign-duration: uint,
    start-block: uint,
    end-block: uint,
    status: (string-ascii 20),
    total-contributors: uint,
    created-at: uint
  }
)

(define-map campaign-contributions
  { campaign-id: uint, contributor: principal }
  { amount: uint, contribution-date: uint, refunded: bool }
)

(define-map contributor-campaigns
  { contributor: principal }
  { campaign-count: uint, total-contributed: uint }
)

;; Public Functions

;; Create crowdfunding campaign
(define-public (create-campaign
  (property-id uint)
  (funding-goal uint)
  (minimum-contribution uint)
  (campaign-duration uint))
  (let ((campaign-id (var-get next-campaign-id)))
    (asserts! (> funding-goal u0) ERR-INVALID-INPUT)
    (asserts! (> minimum-contribution u0) ERR-INVALID-INPUT)
    (asserts! (> campaign-duration u0) ERR-INVALID-INPUT)
    (asserts! (<= campaign-duration u52560) ERR-INVALID-INPUT) ;; Max 1 year

    (map-set crowdfunding-campaigns
      { campaign-id: campaign-id }
      {
        property-id: property-id,
        creator: tx-sender,
        funding-goal: funding-goal,
        current-funding: u0,
        minimum-contribution: minimum-contribution,
        campaign-duration: campaign-duration,
        start-block: block-height,
        end-block: (+ block-height campaign-duration),
        status: "active",
        total-contributors: u0,
        created-at: block-height
      }
    )

    (var-set next-campaign-id (+ campaign-id u1))
    (ok campaign-id)
  )
)

;; Contribute to campaign
(define-public (contribute-to-campaign (campaign-id uint) (amount uint))
  (let (
    (campaign (unwrap! (map-get? crowdfunding-campaigns { campaign-id: campaign-id }) ERR-CAMPAIGN-NOT-FOUND))
    (existing-contribution (default-to
                           { amount: u0, contribution-date: u0, refunded: false }
                           (map-get? campaign-contributions { campaign-id: campaign-id, contributor: tx-sender })))
    (contributor-stats (default-to
                       { campaign-count: u0, total-contributed: u0 }
                       (map-get? contributor-campaigns { contributor: tx-sender })))
  )
    (asserts! (is-eq (get status campaign) "active") ERR-CAMPAIGN-ENDED)
    (asserts! (<= block-height (get end-block campaign)) ERR-CAMPAIGN-ENDED)
    (asserts! (>= amount (get minimum-contribution campaign)) ERR-INVALID-INPUT)

    ;; Transfer contribution to contract
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))

    ;; Update campaign
    (map-set crowdfunding-campaigns
      { campaign-id: campaign-id }
      (merge campaign {
        current-funding: (+ (get current-funding campaign) amount),
        total-contributors: (if (is-eq (get amount existing-contribution) u0)
                            (+ (get total-contributors campaign) u1)
                            (get total-contributors campaign))
      })
    )

    ;; Update contribution record
    (map-set campaign-contributions
      { campaign-id: campaign-id, contributor: tx-sender }
      {
        amount: (+ (get amount existing-contribution) amount),
        contribution-date: block-height,
        refunded: false
      }
    )

    ;; Update contributor statistics
    (map-set contributor-campaigns
      { contributor: tx-sender }
      {
        campaign-count: (if (is-eq (get amount existing-contribution) u0)
                        (+ (get campaign-count contributor-stats) u1)
                        (get campaign-count contributor-stats)),
        total-contributed: (+ (get total-contributed contributor-stats) amount)
      }
    )

    (ok true)
  )
)

;; Finalize successful campaign
(define-public (finalize-campaign (campaign-id uint))
  (let ((campaign (unwrap! (map-get? crowdfunding-campaigns { campaign-id: campaign-id }) ERR-CAMPAIGN-NOT-FOUND)))
    (asserts! (is-eq tx-sender (get creator campaign)) ERR-NOT-AUTHORIZED)
    (asserts! (> block-height (get end-block campaign)) ERR-CAMPAIGN-NOT-ENDED)
    (asserts! (>= (get current-funding campaign) (get funding-goal campaign)) ERR-GOAL-NOT-REACHED)
    (asserts! (is-eq (get status campaign) "active") ERR-CAMPAIGN-ENDED)

    ;; Calculate platform fee
    (let (
      (total-funding (get current-funding campaign))
      (platform-fee (/ (* total-funding (var-get platform-fee-rate)) u10000))
      (creator-amount (- total-funding platform-fee))
    )
      ;; Transfer funds to creator (minus platform fee)
      (try! (as-contract (stx-transfer? creator-amount tx-sender (get creator campaign))))

      ;; Transfer platform fee to contract owner
      (try! (as-contract (stx-transfer? platform-fee tx-sender CONTRACT-OWNER)))

      ;; Update campaign status
      (map-set crowdfunding-campaigns
        { campaign-id: campaign-id }
        (merge campaign { status: "successful" })
      )

      (ok true)
    )
  )
)

;; Request refund for failed campaign
(define-public (request-refund (campaign-id uint))
  (let (
    (campaign (unwrap! (map-get? crowdfunding-campaigns { campaign-id: campaign-id }) ERR-CAMPAIGN-NOT-FOUND))
    (contribution (unwrap! (map-get? campaign-contributions { campaign-id: campaign-id, contributor: tx-sender }) ERR-INSUFFICIENT-FUNDS))
  )
    (asserts! (> block-height (get end-block campaign)) ERR-CAMPAIGN-NOT-ENDED)
    (asserts! (< (get current-funding campaign) (get funding-goal campaign)) ERR-GOAL-NOT-REACHED)
    (asserts! (not (get refunded contribution)) ERR-ALREADY-REFUNDED)
    (asserts! (> (get amount contribution) u0) ERR-INSUFFICIENT-FUNDS)

    ;; Transfer refund to contributor
    (try! (as-contract (stx-transfer? (get amount contribution) tx-sender tx-sender)))

    ;; Mark as refunded
    (map-set campaign-contributions
      { campaign-id: campaign-id, contributor: tx-sender }
      (merge contribution { refunded: true })
    )

    ;; Update campaign status if not already marked as failed
    (if (is-eq (get status campaign) "active")
      (map-set crowdfunding-campaigns
        { campaign-id: campaign-id }
        (merge campaign { status: "failed" })
      )
      true
    )

    (ok true)
  )
)

;; Cancel campaign (only creator, before end)
(define-public (cancel-campaign (campaign-id uint))
  (let ((campaign (unwrap! (map-get? crowdfunding-campaigns { campaign-id: campaign-id }) ERR-CAMPAIGN-NOT-FOUND)))
    (asserts! (is-eq tx-sender (get creator campaign)) ERR-NOT-AUTHORIZED)
    (asserts! (<= block-height (get end-block campaign)) ERR-CAMPAIGN-ENDED)
    (asserts! (is-eq (get status campaign) "active") ERR-CAMPAIGN-ENDED)

    (map-set crowdfunding-campaigns
      { campaign-id: campaign-id }
      (merge campaign { status: "cancelled" })
    )
    (ok true)
  )
)

;; Admin Functions

;; Set platform fee rate (only contract owner)
(define-public (set-platform-fee-rate (new-rate uint))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (asserts! (<= new-rate u1000) ERR-INVALID-INPUT) ;; Max 10%
    (var-set platform-fee-rate new-rate)
    (ok true)
  )
)

;; Emergency campaign closure (only contract owner)
(define-public (emergency-close-campaign (campaign-id uint))
  (let ((campaign (unwrap! (map-get? crowdfunding-campaigns { campaign-id: campaign-id }) ERR-CAMPAIGN-NOT-FOUND)))
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)

    (map-set crowdfunding-campaigns
      { campaign-id: campaign-id }
      (merge campaign { status: "emergency-closed" })
    )
    (ok true)
  )
)

;; Read-only Functions

;; Get campaign details
(define-read-only (get-campaign (campaign-id uint))
  (map-get? crowdfunding-campaigns { campaign-id: campaign-id })
)

;; Get contribution details
(define-read-only (get-contribution (campaign-id uint) (contributor principal))
  (map-get? campaign-contributions { campaign-id: campaign-id, contributor: contributor })
)

;; Get contributor statistics
(define-read-only (get-contributor-stats (contributor principal))
  (map-get? contributor-campaigns { contributor: contributor })
)

;; Check if campaign is active
(define-read-only (is-campaign-active (campaign-id uint))
  (match (map-get? crowdfunding-campaigns { campaign-id: campaign-id })
    campaign (and
              (is-eq (get status campaign) "active")
              (<= block-height (get end-block campaign)))
    false
  )
)

;; Calculate campaign progress percentage
(define-read-only (get-campaign-progress (campaign-id uint))
  (match (map-get? crowdfunding-campaigns { campaign-id: campaign-id })
    campaign (/ (* (get current-funding campaign) u10000) (get funding-goal campaign))
    u0
  )
)

;; Get time remaining in campaign
(define-read-only (get-time-remaining (campaign-id uint))
  (match (map-get? crowdfunding-campaigns { campaign-id: campaign-id })
    campaign (if (<= block-height (get end-block campaign))
               (- (get end-block campaign) block-height)
               u0)
    u0
  )
)

;; Get next campaign ID
(define-read-only (get-next-campaign-id)
  (var-get next-campaign-id)
)

;; Get platform fee rate
(define-read-only (get-platform-fee-rate)
  (var-get platform-fee-rate)
)

;; Get contract balance
(define-read-only (get-contract-balance)
  (stx-get-balance (as-contract tx-sender))
)
