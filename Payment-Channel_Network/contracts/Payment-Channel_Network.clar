;; Payment Channel Network Contract
;; A Lightning-like payment channel system for Stacks

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-unauthorized (err u102))
(define-constant err-insufficient-funds (err u103))
(define-constant err-channel-closed (err u104))
(define-constant err-invalid-state (err u105))
(define-constant err-timeout-not-reached (err u106))
(define-constant err-already-exists (err u107))
(define-constant err-invalid-signature (err u108))
(define-constant err-channel-disputed (err u109))

;; Channel states
(define-constant channel-pending u0)
(define-constant channel-open u1)
(define-constant channel-closing u2)
(define-constant channel-closed u3)
(define-constant channel-disputed u4)

;; Data Variables
(define-data-var next-channel-id uint u1)
(define-data-var dispute-timeout uint u144) ;; ~24 hours in blocks equivalent
(define-data-var min-channel-amount uint u1000000) ;; 1 STX minimum

;; Channel structure
(define-map channels
  uint ;; channel-id
  {
    party-a: principal,
    party-b: principal,
    balance-a: uint,
    balance-b: uint,
    total-capacity: uint,
    state: uint,
    nonce: uint,
    timeout-height: uint,
    last-update: uint,
    dispute-started: (optional uint)
  }
)

;; Payment states for atomic routing
(define-map payment-states
  {channel-id: uint, payment-hash: (buff 32)}
  {
    amount: uint,
    sender: principal,
    receiver: principal,
    timeout: uint,
    preimage: (optional (buff 32)),
    claimed: bool
  }
)

;; Channel commitments (signed states)
(define-map channel-commitments
  {channel-id: uint, nonce: uint}
  {
    balance-a: uint,
    balance-b: uint,
    signature-a: (optional (buff 65)),
    signature-b: (optional (buff 65)),
    timestamp: uint
  }
)

;; Routing table for payment paths
(define-map routing-table
  {from: principal, to: principal}
  {
    path: (list 10 uint), ;; list of channel IDs
    fee-rate: uint
  }
)

;; User balances in the network
(define-map user-balances
  principal
  uint
)

;; Events
(define-data-var event-nonce uint u0)

;; Helper Functions

;; Generate unique timeout based on current state
(define-private (generate-timeout)
  (+ (get-current-time) (var-get dispute-timeout))
)

;; Get current time approximation (using tx nonce + data var)
(define-private (get-current-time)
  (+ (var-get event-nonce) u1)
)

;; Update time counter
(define-private (increment-time)
  (var-set event-nonce (+ (var-get event-nonce) u1))
)

;; Check if user is party to channel
(define-private (is-channel-party (channel-id uint) (user principal))
  (match (map-get? channels channel-id)
    channel (or (is-eq user (get party-a channel))
                (is-eq user (get party-b channel)))
    false
  )
)

;; Get user balance in channel
(define-private (get-user-channel-balance (channel-id uint) (user principal))
  (match (map-get? channels channel-id)
    channel 
      (if (is-eq user (get party-a channel))
          (get balance-a channel)
          (if (is-eq user (get party-b channel))
              (get balance-b channel)
              u0))
    u0
  )
)

;; Public Functions

;; Create a new payment channel
(define-public (create-channel (party-b principal) (initial-deposit uint))
  (let (
    (channel-id (var-get next-channel-id))
    (current-time (get-current-time))
  )
    (asserts! (>= initial-deposit (var-get min-channel-amount)) err-insufficient-funds)
    (asserts! (not (is-eq tx-sender party-b)) err-invalid-state)
    
    ;; Transfer initial deposit from party A
    (try! (stx-transfer? initial-deposit tx-sender (as-contract tx-sender)))
    
    ;; Create channel
    (map-set channels channel-id
      {
        party-a: tx-sender,
        party-b: party-b,
        balance-a: initial-deposit,
        balance-b: u0,
        total-capacity: initial-deposit,
        state: channel-pending,
        nonce: u0,
        timeout-height: (generate-timeout),
        last-update: current-time,
        dispute-started: none
      }
    )
    
    ;; Increment channel ID for next channel
    (var-set next-channel-id (+ channel-id u1))
    (increment-time)
    
    (print {
      event: "channel-created",
      channel-id: channel-id,
      party-a: tx-sender,
      party-b: party-b,
      initial-deposit: initial-deposit
    })
    
    (ok channel-id)
  )
)

;; Party B accepts and funds the channel
(define-public (fund-channel (channel-id uint) (amount uint))
  (let (
    (channel (unwrap! (map-get? channels channel-id) err-not-found))
    (current-time (get-current-time))
  )
    (asserts! (is-eq tx-sender (get party-b channel)) err-unauthorized)
    (asserts! (is-eq (get state channel) channel-pending) err-invalid-state)
    (asserts! (>= amount (var-get min-channel-amount)) err-insufficient-funds)
    
    ;; Transfer deposit from party B
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
    
    ;; Update channel to open state
    (map-set channels channel-id
      (merge channel {
        balance-b: amount,
        total-capacity: (+ (get total-capacity channel) amount),
        state: channel-open,
        last-update: current-time
      })
    )
    
    (increment-time)
    
    (print {
      event: "channel-funded",
      channel-id: channel-id,
      party-b: tx-sender,
      amount: amount
    })
    
    (ok true)
  )
)

;; Update channel state (off-chain state commitment)
(define-public (update-channel-state 
  (channel-id uint) 
  (new-balance-a uint) 
  (new-balance-b uint) 
  (nonce uint)
  (signature (buff 65))
)
  (let (
    (channel (unwrap! (map-get? channels channel-id) err-not-found))
    (current-time (get-current-time))
  )
    (asserts! (is-channel-party channel-id tx-sender) err-unauthorized)
    (asserts! (is-eq (get state channel) channel-open) err-invalid-state)
    (asserts! (> nonce (get nonce channel)) err-invalid-state)
    (asserts! (is-eq (+ new-balance-a new-balance-b) (get total-capacity channel)) err-invalid-state)
    
    ;; Store the commitment
    (map-set channel-commitments {channel-id: channel-id, nonce: nonce}
      {
        balance-a: new-balance-a,
        balance-b: new-balance-b,
        signature-a: (if (is-eq tx-sender (get party-a channel)) (some signature) none),
        signature-b: (if (is-eq tx-sender (get party-b channel)) (some signature) none),
        timestamp: current-time
      }
    )
    
    (increment-time)
    
    (print {
      event: "channel-state-updated",
      channel-id: channel-id,
      nonce: nonce,
      signer: tx-sender
    })
    
    (ok true)
  )
)

;; Cooperative channel close
(define-public (close-channel-cooperative 
  (channel-id uint)
  (final-balance-a uint)
  (final-balance-b uint)
  (signature-a (buff 65))
  (signature-b (buff 65))
)
  (let (
    (channel (unwrap! (map-get? channels channel-id) err-not-found))
    (current-time (get-current-time))
  )
    (asserts! (is-channel-party channel-id tx-sender) err-unauthorized)
    (asserts! (is-eq (get state channel) channel-open) err-invalid-state)
    (asserts! (is-eq (+ final-balance-a final-balance-b) (get total-capacity channel)) err-invalid-state)
    
    ;; TODO: Verify signatures (simplified for this example)
    
    ;; Transfer final balances
    (and (> final-balance-a u0)
         (try! (as-contract (stx-transfer? final-balance-a tx-sender (get party-a channel)))))
    (and (> final-balance-b u0)
         (try! (as-contract (stx-transfer? final-balance-b tx-sender (get party-b channel)))))
    
    ;; Close channel
    (map-set channels channel-id
      (merge channel {
        balance-a: final-balance-a,
        balance-b: final-balance-b,
        state: channel-closed,
        last-update: current-time
      })
    )
    
    (increment-time)
    
    (print {
      event: "channel-closed-cooperative",
      channel-id: channel-id,
      final-balance-a: final-balance-a,
      final-balance-b: final-balance-b
    })
    
    (ok true)
  )
)

;; Unilateral channel close (dispute)
(define-public (close-channel-unilateral (channel-id uint))
  (let (
    (channel (unwrap! (map-get? channels channel-id) err-not-found))
    (current-time (get-current-time))
  )
    (asserts! (is-channel-party channel-id tx-sender) err-unauthorized)
    (asserts! (is-eq (get state channel) channel-open) err-invalid-state)
    
    ;; Start dispute period
    (map-set channels channel-id
      (merge channel {
        state: channel-disputed,
        dispute-started: (some current-time),
        last-update: current-time
      })
    )
    
    (increment-time)
    
    (print {
      event: "channel-dispute-started",
      channel-id: channel-id,
      initiator: tx-sender
    })
    
    (ok true)
  )
)

;; Finalize disputed channel after timeout
(define-public (finalize-disputed-channel (channel-id uint))
  (let (
    (channel (unwrap! (map-get? channels channel-id) err-not-found))
    (current-time (get-current-time))
    (dispute-start (unwrap! (get dispute-started channel) err-invalid-state))
  )
    (asserts! (is-eq (get state channel) channel-disputed) err-invalid-state)
    (asserts! (>= (- current-time dispute-start) (var-get dispute-timeout)) err-timeout-not-reached)
    
    ;; Use latest committed state or fall back to current balances
    (let (
      (final-balance-a (get balance-a channel))
      (final-balance-b (get balance-b channel))
    )
      ;; Transfer final balances
      (and (> final-balance-a u0)
           (try! (as-contract (stx-transfer? final-balance-a tx-sender (get party-a channel)))))
      (and (> final-balance-b u0)
           (try! (as-contract (stx-transfer? final-balance-b tx-sender (get party-b channel)))))
      
      ;; Close channel
      (map-set channels channel-id
        (merge channel {
          state: channel-closed,
          last-update: current-time
        })
      )
      
      (increment-time)
      
      (print {
        event: "channel-finalized",
        channel-id: channel-id,
        final-balance-a: final-balance-a,
        final-balance-b: final-balance-b
      })
      
      (ok true)
    )
  )
)

;; Create Hash Time Locked Contract (HTLC) for routing payments
(define-public (create-htlc 
  (channel-id uint)
  (payment-hash (buff 32))
  (amount uint)
  (receiver principal)
  (timeout-duration uint)
)
  (let (
    (channel (unwrap! (map-get? channels channel-id) err-not-found))
    (current-time (get-current-time))
    (user-balance (get-user-channel-balance channel-id tx-sender))
  )
    (asserts! (is-channel-party channel-id tx-sender) err-unauthorized)
    (asserts! (is-eq (get state channel) channel-open) err-invalid-state)
    (asserts! (>= user-balance amount) err-insufficient-funds)
    
    ;; Create HTLC
    (map-set payment-states {channel-id: channel-id, payment-hash: payment-hash}
      {
        amount: amount,
        sender: tx-sender,
        receiver: receiver,
        timeout: (+ current-time timeout-duration),
        preimage: none,
        claimed: false
      }
    )
    
    (increment-time)
    
    (print {
      event: "htlc-created",
      channel-id: channel-id,
      payment-hash: payment-hash,
      amount: amount,
      sender: tx-sender,
      receiver: receiver
    })
    
    (ok true)
  )
)

;; Claim HTLC with preimage
(define-public (claim-htlc 
  (channel-id uint)
  (payment-hash (buff 32))
  (preimage (buff 32))
)
  (let (
    (htlc (unwrap! (map-get? payment-states {channel-id: channel-id, payment-hash: payment-hash}) err-not-found))
    (current-time (get-current-time))
  )
    (asserts! (is-eq tx-sender (get receiver htlc)) err-unauthorized)
    (asserts! (not (get claimed htlc)) err-invalid-state)
    (asserts! (< current-time (get timeout htlc)) err-timeout-not-reached)
    
    ;; Verify preimage matches hash (simplified - in production use proper hash verification)
    ;; TODO: Add proper hash verification
    
    ;; Update HTLC state
    (map-set payment-states {channel-id: channel-id, payment-hash: payment-hash}
      (merge htlc {
        preimage: (some preimage),
        claimed: true
      })
    )
    
    (increment-time)
    
    (print {
      event: "htlc-claimed",
      channel-id: channel-id,
      payment-hash: payment-hash,
      claimer: tx-sender
    })
    
    (ok preimage)
  )
)

;; Read-only functions

(define-read-only (get-channel (channel-id uint))
  (map-get? channels channel-id)
)

(define-read-only (get-channel-commitment (channel-id uint) (nonce uint))
  (map-get? channel-commitments {channel-id: channel-id, nonce: nonce})
)

(define-read-only (get-htlc (channel-id uint) (payment-hash (buff 32)))
  (map-get? payment-states {channel-id: channel-id, payment-hash: payment-hash})
)

(define-read-only (get-user-balance (user principal))
  (default-to u0 (map-get? user-balances user))
)

(define-read-only (get-routing-path (from principal) (to principal))
  (map-get? routing-table {from: from, to: to})
)

(define-read-only (get-next-channel-id)
  (var-get next-channel-id)
)

;; Admin functions

(define-public (set-dispute-timeout (new-timeout uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (var-set dispute-timeout new-timeout)
    (ok true)
  )
)

(define-public (set-min-channel-amount (new-amount uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (var-set min-channel-amount new-amount)
    (ok true)
  )
)