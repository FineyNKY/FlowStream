;; FlowStream - Next-Generation Continuous Payment Protocol
;; A smart contract for automated value flows and real-time payments on Stacks

;; Constants
(define-constant protocol-admin tx-sender)
(define-constant err-admin-only (err u500))
(define-constant err-flow-not-exists (err u501))
(define-constant err-balance-too-low (err u502))
(define-constant err-invalid-input (err u503))
(define-constant err-flow-paused (err u504))
(define-constant err-access-denied (err u505))

;; Data Variables
(define-data-var platform-fee-basis uint u250) ;; 2.5% platform fee
(define-data-var min-flow-amount uint u750) ;; Minimum 750 micro-STX per flow

;; Data Maps
(define-map payment-flows
    { flow-id: uint }
    {
        creator: principal,
        beneficiary: principal,
        flow-rate: uint,
        total-locked: uint,
        genesis-block: uint,
        terminus-block: uint,
        withdrawn-total: uint,
        flow-status: bool
    }
)

(define-map account-balances
    { account: principal }
    { available-balance: uint }
)

(define-map flow-counter
    { counter-key: bool }
    { next-flow-id: uint }
)

;; Initialize flow counter
(map-set flow-counter { counter-key: true } { next-flow-id: u0 })

;; Read-only functions

(define-read-only (get-flow-info (flow-id uint))
    (map-get? payment-flows { flow-id: flow-id })
)

(define-read-only (get-account-balance (account principal))
    (default-to u0 (get available-balance (map-get? account-balances { account: account })))
)

(define-read-only (get-platform-fee-basis)
    (var-get platform-fee-basis)
)

(define-read-only (get-min-flow-amount)
    (var-get min-flow-amount)
)

(define-read-only (compute-withdrawable-amount (flow-id uint))
    (match (map-get? payment-flows { flow-id: flow-id })
        flow-info
        (let
            (
                (current-block stacks-block-height)
                (genesis-block (get genesis-block flow-info))
                (terminus-block (get terminus-block flow-info))
                (flow-rate (get flow-rate flow-info))
                (withdrawn-total (get withdrawn-total flow-info))
                (flow-status (get flow-status flow-info))
            )
            (if (and flow-status (>= current-block genesis-block))
                (let
                    (
                        (blocks-elapsed (if (>= current-block terminus-block)
                                       (- terminus-block genesis-block)
                                       (- current-block genesis-block)))
                        (accrued-amount (* blocks-elapsed flow-rate))
                    )
                    (if (>= accrued-amount withdrawn-total)
                        (ok (- accrued-amount withdrawn-total))
                        (ok u0)
                    )
                )
                (ok u0)
            )
        )
        (err err-flow-not-exists)
    )
)

;; Public functions

(define-public (add-balance (amount uint))
    (let
        (
            (current-balance (get-account-balance tx-sender))
        )
        (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
        (map-set account-balances 
            { account: tx-sender } 
            { available-balance: (+ current-balance amount) }
        )
        (ok true)
    )
)

(define-public (remove-balance (amount uint))
    (let
        (
            (current-balance (get-account-balance tx-sender))
        )
        (asserts! (>= current-balance amount) err-balance-too-low)
        (try! (as-contract (stx-transfer? amount tx-sender tx-sender)))
        (map-set account-balances 
            { account: tx-sender } 
            { available-balance: (- current-balance amount) }
        )
        (ok true)
    )
)

(define-public (initiate-flow (beneficiary principal) (flow-rate uint) (flow-duration uint))
    (let
        (
            (flow-id (+ (default-to u0 (get next-flow-id (map-get? flow-counter { counter-key: true }))) u1))
            (total-locked (* flow-rate flow-duration))
            (creator-balance (get-account-balance tx-sender))
        )
        ;; Validate inputs
        (asserts! (>= total-locked (var-get min-flow-amount)) err-invalid-input)
        (asserts! (> flow-rate u0) err-invalid-input)
        (asserts! (> flow-duration u0) err-invalid-input)
        (asserts! (>= creator-balance total-locked) err-balance-too-low)
        
        ;; Deduct from creator balance
        (map-set account-balances 
            { account: tx-sender } 
            { available-balance: (- creator-balance total-locked) }
        )
        
        ;; Create payment flow
        (map-set payment-flows
            { flow-id: flow-id }
            {
                creator: tx-sender,
                beneficiary: beneficiary,
                flow-rate: flow-rate,
                total-locked: total-locked,
                genesis-block: stacks-block-height,
                terminus-block: (+ stacks-block-height flow-duration),
                withdrawn-total: u0,
                flow-status: true
            }
        )
        
        ;; Update flow counter
        (map-set flow-counter { counter-key: true } { next-flow-id: flow-id })
        
        (ok flow-id)
    )
)

(define-public (collect-payment (flow-id uint))
    (match (map-get? payment-flows { flow-id: flow-id })
        flow-info
        (let
            (
                (beneficiary (get beneficiary flow-info))
                (withdrawable-result (compute-withdrawable-amount flow-id))
            )
            (asserts! (is-eq tx-sender beneficiary) err-access-denied)
            (asserts! (get flow-status flow-info) err-flow-paused)
            
            (match withdrawable-result
                withdrawable-amount
                (if (> withdrawable-amount u0)
                    (let
                        (
                            (platform-fee (/ (* withdrawable-amount (var-get platform-fee-basis)) u10000))
                            (net-payment (- withdrawable-amount platform-fee))
                            (current-withdrawn (get withdrawn-total flow-info))
                        )
                        ;; Transfer to beneficiary
                        (try! (as-contract (stx-transfer? net-payment tx-sender beneficiary)))
                        
                        ;; Transfer platform fee to admin
                        (try! (as-contract (stx-transfer? platform-fee tx-sender protocol-admin)))
                        
                        ;; Update flow withdrawn amount
                        (map-set payment-flows
                            { flow-id: flow-id }
                            (merge flow-info { withdrawn-total: (+ current-withdrawn withdrawable-amount) })
                        )
                        
                        (ok net-payment)
                    )
                    (ok u0)
                )
                error-code
                error-code
            )
        )
        err-flow-not-exists
    )
)

(define-public (halt-flow (flow-id uint))
    (match (map-get? payment-flows { flow-id: flow-id })
        flow-info
        (let
            (
                (creator (get creator flow-info))
                (beneficiary (get beneficiary flow-info))
                (total-locked (get total-locked flow-info))
                (withdrawn-total (get withdrawn-total flow-info))
            )
            (asserts! (or (is-eq tx-sender creator) (is-eq tx-sender beneficiary)) err-access-denied)
            (asserts! (get flow-status flow-info) err-flow-paused)
            
            ;; First, allow beneficiary to collect any pending payment
            (match (compute-withdrawable-amount flow-id)
                withdrawable-amount
                (if (> withdrawable-amount u0)
                    (let
                        (
                            (platform-fee (/ (* withdrawable-amount (var-get platform-fee-basis)) u10000))
                            (net-payment (- withdrawable-amount platform-fee))
                        )
                        (try! (as-contract (stx-transfer? net-payment tx-sender beneficiary)))
                        (try! (as-contract (stx-transfer? platform-fee tx-sender protocol-admin)))
                        (map-set payment-flows
                            { flow-id: flow-id }
                            (merge flow-info { withdrawn-total: (+ withdrawn-total withdrawable-amount) })
                        )
                        true
                    )
                    true
                )
                error-code
                false
            )
            
            ;; Return remaining locked funds to creator
            (let
                (
                    (final-withdrawn (get withdrawn-total (unwrap-panic (map-get? payment-flows { flow-id: flow-id }))))
                    (remaining-balance (- total-locked final-withdrawn))
                    (creator-balance (get-account-balance creator))
                )
                (if (> remaining-balance u0)
                    (map-set account-balances 
                        { account: creator } 
                        { available-balance: (+ creator-balance remaining-balance) }
                    )
                    true
                )
            )
            
            ;; Mark flow as inactive
            (map-set payment-flows
                { flow-id: flow-id }
                (merge flow-info { flow-status: false })
            )
            
            (ok true)
        )
        err-flow-not-exists
    )
)

;; Admin functions

(define-public (set-platform-fee (new-fee-basis uint))
    (begin
        (asserts! (is-eq tx-sender protocol-admin) err-admin-only)
        (asserts! (<= new-fee-basis u1500) err-invalid-input) ;; Max 15% fee
        (var-set platform-fee-basis new-fee-basis)
        (ok true)
    )
)

(define-public (set-min-flow-amount (new-minimum uint))
    (begin
        (asserts! (is-eq tx-sender protocol-admin) err-admin-only)
        (var-set min-flow-amount new-minimum)
        (ok true)
    )
)