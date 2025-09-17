;; Contract owner and operator controls
(define-constant HUB-OPERATOR tx-sender)
(define-constant ERR-NOT-AUTHORIZED (err u100))
(define-constant ERR-INVALID-BATCH (err u101))
(define-constant ERR-BATCH-NOT-FOUND (err u102))
(define-constant ERR-CHALLENGE-EXPIRED (err u103))
(define-constant ERR-INSUFFICIENT-DEPOSIT (err u104))
(define-constant ERR-INVALID-PROOF (err u105))
(define-constant ERR-WITHDRAWAL-PENDING (err u106))

;; Layer 2 configuration constants
(define-constant MIN-DEPOSIT u1000000) ;; 1 STX minimum deposit
(define-constant CHALLENGE-PERIOD u1440) ;; ~1 day in blocks
(define-constant BATCH-SIZE u100) ;; Max transactions per batch
(define-constant FRAUD-PROOF-REWARD u500000) ;; 0.5 STX reward

;; State root and batch management
(define-map state-batches
  { batch-id: uint }
  {
    operator: principal,
    state-root: (string-ascii 64),
    transaction-count: uint,
    batch-hash: (string-ascii 64),
    submit-block: uint,
    challenge-deadline: uint,
    is-finalized: bool,
    is-challenged: bool
  }
)

;; User balances in Layer 2
(define-map l2-balances
  { user: principal }
  {
    balance: uint,
    nonce: uint,
    last-update-batch: uint,
    withdrawal-pending: uint,
    withdrawal-block: uint
  }
)

;; Fraud proof challenges
(define-map fraud-challenges
  { challenge-id: uint, batch-id: uint }
  {
    challenger: principal,
    disputed-tx-index: uint,
    challenge-bond: uint,
    challenge-block: uint,
    is-resolved: bool,
    is-valid: bool
  }
)

;; Withdrawal requests
(define-map withdrawal-requests
  { user: principal, withdrawal-id: uint }
  {
    amount: uint,
    request-block: uint,
    batch-id: uint,
    is-processed: bool
  }
)

;; Operator registry and staking
(define-map operators
  { operator: principal }
  {
    stake-amount: uint,
    is-active: bool,
    batches-submitted: uint,
    successful-challenges: uint,
    failed-challenges: uint
  }
)

;; Contract state variables
(define-data-var next-batch-id uint u1)
(define-data-var next-challenge-id uint u1)
(define-data-var next-withdrawal-id uint u1)
(define-data-var total-l2-supply uint u0)
(define-data-var current-state-root (string-ascii 64) "genesis-state-root")

;; Helper function to validate state root format
(define-private (validate-state-root (state-root (string-ascii 64)))
  (let ((root-len (len state-root)))
    (and (> root-len u0) (<= root-len u64))))

;; Helper function to validate batch hash format
(define-private (validate-batch-hash (batch-hash (string-ascii 64)))
  (let ((hash-len (len batch-hash)))
    (and (> hash-len u0) (<= hash-len u64))))

;; Deposit funds to Layer 2
(define-public (deposit-to-l2 (amount uint))
  (let ((user-balance (default-to { balance: u0, nonce: u0, last-update-batch: u0, withdrawal-pending: u0, withdrawal-block: u0 }
                                   (map-get? l2-balances { user: tx-sender }))))
    (asserts! (>= amount MIN-DEPOSIT) ERR-INSUFFICIENT-DEPOSIT)
    (asserts! (>= (stx-get-balance tx-sender) amount) ERR-INSUFFICIENT-DEPOSIT)
    
    ;; Transfer funds to contract
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
    
    ;; Update L2 balance
    (map-set l2-balances
      { user: tx-sender }
      (merge user-balance {
        balance: (+ (get balance user-balance) amount),
        last-update-batch: (var-get next-batch-id)
      }))
    
    ;; Update total L2 supply
    (var-set total-l2-supply (+ (var-get total-l2-supply) amount))
    
    (ok true)))

;; Operator submits new state batch
(define-public (submit-batch (state-root (string-ascii 64)) (transaction-count uint) (batch-hash (string-ascii 64)))
  (let ((batch-id (var-get next-batch-id))
        (operator-data (map-get? operators { operator: tx-sender })))
    
    ;; Validation
    (asserts! (validate-state-root state-root) ERR-INVALID-BATCH)
    (asserts! (validate-batch-hash batch-hash) ERR-INVALID-BATCH)
    (asserts! (<= transaction-count BATCH-SIZE) ERR-INVALID-BATCH)
    (asserts! (> transaction-count u0) ERR-INVALID-BATCH)
    (asserts! (is-some operator-data) ERR-NOT-AUTHORIZED)
    (asserts! (get is-active (unwrap! operator-data ERR-NOT-AUTHORIZED)) ERR-NOT-AUTHORIZED)
    
    ;; Submit batch
    (map-set state-batches
      { batch-id: batch-id }
      {
        operator: tx-sender,
        state-root: state-root,
        transaction-count: transaction-count,
        batch-hash: batch-hash,
        submit-block: block-height,
        challenge-deadline: (+ block-height CHALLENGE-PERIOD),
        is-finalized: false,
        is-challenged: false
      })
    
    ;; Update current state root
    (var-set current-state-root state-root)
    (var-set next-batch-id (+ batch-id u1))
    
    ;; Update operator stats
    (map-set operators
      { operator: tx-sender }
      (merge (unwrap! operator-data ERR-NOT-AUTHORIZED) {
        batches-submitted: (+ (get batches-submitted (unwrap! operator-data ERR-NOT-AUTHORIZED)) u1)
      }))
    
    (ok batch-id)))

;; Submit fraud proof challenge
(define-public (challenge-batch (batch-id uint) (disputed-tx-index uint) (fraud-proof (string-ascii 256)))
  (let ((batch-data (unwrap! (map-get? state-batches { batch-id: batch-id }) ERR-BATCH-NOT-FOUND))
        (challenge-id (var-get next-challenge-id)))
    
    (asserts! (not (get is-finalized batch-data)) ERR-CHALLENGE-EXPIRED)
    (asserts! (<= block-height (get challenge-deadline batch-data)) ERR-CHALLENGE-EXPIRED)
    (asserts! (< disputed-tx-index (get transaction-count batch-data)) ERR-INVALID-PROOF)
    (asserts! (>= (stx-get-balance tx-sender) FRAUD-PROOF-REWARD) ERR-INSUFFICIENT-DEPOSIT)
    
    ;; Lock challenge bond
    (try! (stx-transfer? FRAUD-PROOF-REWARD tx-sender (as-contract tx-sender)))
    
    ;; Create challenge
    (map-set fraud-challenges
      { challenge-id: challenge-id, batch-id: batch-id }
      {
        challenger: tx-sender,
        disputed-tx-index: disputed-tx-index,
        challenge-bond: FRAUD-PROOF-REWARD,
        challenge-block: block-height,
        is-resolved: false,
        is-valid: false
      })
    
    ;; Mark batch as challenged
    (map-set state-batches
      { batch-id: batch-id }
      (merge batch-data { is-challenged: true }))
    
    (var-set next-challenge-id (+ challenge-id u1))
    (ok challenge-id)))

;; Finalize batch after challenge period
(define-public (finalize-batch (batch-id uint))
  (let ((batch-data (unwrap! (map-get? state-batches { batch-id: batch-id }) ERR-BATCH-NOT-FOUND)))
    (asserts! (not (get is-finalized batch-data)) ERR-INVALID-BATCH)
    (asserts! (not (get is-challenged batch-data)) ERR-INVALID-BATCH)
    (asserts! (> block-height (get challenge-deadline batch-data)) ERR-CHALLENGE-EXPIRED)
    
    ;; Finalize batch
    (map-set state-batches
      { batch-id: batch-id }
      (merge batch-data { is-finalized: true }))
    
    (ok true)))

;; Initiate withdrawal from Layer 2
(define-public (initiate-withdrawal (amount uint))
  (let ((user-balance (unwrap! (map-get? l2-balances { user: tx-sender }) ERR-INSUFFICIENT-DEPOSIT))
        (withdrawal-id (var-get next-withdrawal-id)))
    
    (asserts! (>= (get balance user-balance) amount) ERR-INSUFFICIENT-DEPOSIT)
    (asserts! (is-eq (get withdrawal-pending user-balance) u0) ERR-WITHDRAWAL-PENDING)
    
    ;; Update user balance
    (map-set l2-balances
      { user: tx-sender }
      (merge user-balance {
        balance: (- (get balance user-balance) amount),
        withdrawal-pending: amount,
        withdrawal-block: block-height
      }))
    
    ;; Create withdrawal request
    (map-set withdrawal-requests
      { user: tx-sender, withdrawal-id: withdrawal-id }
      {
        amount: amount,
        request-block: block-height,
        batch-id: (var-get next-batch-id),
        is-processed: false
      })
    
    (var-set next-withdrawal-id (+ withdrawal-id u1))
    (ok withdrawal-id)))

;; Complete withdrawal after challenge period
(define-public (complete-withdrawal (withdrawal-id uint))
  (let ((withdrawal-data (unwrap! (map-get? withdrawal-requests { user: tx-sender, withdrawal-id: withdrawal-id }) ERR-BATCH-NOT-FOUND))
        (user-balance (unwrap! (map-get? l2-balances { user: tx-sender }) ERR-INSUFFICIENT-DEPOSIT)))
    
    (asserts! (not (get is-processed withdrawal-data)) ERR-INVALID-BATCH)
    (asserts! (> block-height (+ (get request-block withdrawal-data) CHALLENGE-PERIOD)) ERR-CHALLENGE-EXPIRED)
    
    ;; Process withdrawal
    (try! (as-contract (stx-transfer? (get amount withdrawal-data) tx-sender tx-sender)))
    
    ;; Update records
    (map-set withdrawal-requests
      { user: tx-sender, withdrawal-id: withdrawal-id }
      (merge withdrawal-data { is-processed: true }))
    
    (map-set l2-balances
      { user: tx-sender }
      (merge user-balance { withdrawal-pending: u0, withdrawal-block: u0 }))
    
    ;; Update total supply
    (var-set total-l2-supply (- (var-get total-l2-supply) (get amount withdrawal-data)))
    
    (ok true)))

;; Register as Layer 2 operator
(define-public (register-operator (stake-amount uint))
  (begin
    (asserts! (>= stake-amount (* MIN-DEPOSIT u10)) ERR-INSUFFICIENT-DEPOSIT)
    (asserts! (>= (stx-get-balance tx-sender) stake-amount) ERR-INSUFFICIENT-DEPOSIT)
    
    ;; Lock operator stake
    (try! (stx-transfer? stake-amount tx-sender (as-contract tx-sender)))
    
    ;; Register operator
    (map-set operators
      { operator: tx-sender }
      {
        stake-amount: stake-amount,
        is-active: true,
        batches-submitted: u0,
        successful-challenges: u0,
        failed-challenges: u0
      })
    
    (ok true)))

;; Get batch information
(define-read-only (get-batch (batch-id uint))
  (map-get? state-batches { batch-id: batch-id }))

;; Get user Layer 2 balance
(define-read-only (get-l2-balance (user principal))
  (map-get? l2-balances { user: user }))

;; Get current state root
(define-read-only (get-current-state-root)
  (var-get current-state-root))

;; Get scaling hub statistics
(define-read-only (get-hub-stats)
  {
    total-batches: (- (var-get next-batch-id) u1),
    total-l2-supply: (var-get total-l2-supply),
    current-state-root: (var-get current-state-root),
    next-batch-id: (var-get next-batch-id),
    contract-balance: (stx-get-balance (as-contract tx-sender))
  })