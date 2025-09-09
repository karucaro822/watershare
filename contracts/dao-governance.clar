;; DAO Governance Contract
;; Manages community governance, proposals, and treasury for irrigation DAO

;; Constants
(define-constant CONTRACT-OWNER tx-sender)
(define-constant ERR-UNAUTHORIZED (err u200))
(define-constant ERR-INVALID-AMOUNT (err u201))
(define-constant ERR-INSUFFICIENT-BALANCE (err u202))
(define-constant ERR-NOT-MEMBER (err u203))
(define-constant ERR-PROPOSAL-NOT-FOUND (err u204))
(define-constant ERR-ALREADY-VOTED (err u205))
(define-constant ERR-VOTING-ENDED (err u206))
(define-constant ERR-VOTING-ACTIVE (err u207))
(define-constant ERR-INSUFFICIENT-VOTES (err u208))
(define-constant ERR-PROPOSAL-EXECUTED (err u209))
(define-constant ERR-PAUSED (err u210))
(define-constant ERR-INVALID-DURATION (err u211))

;; Governance Constants
(define-constant VOTING-DURATION u1440) ;; ~10 days in blocks
(define-constant MIN-QUORUM u51) ;; 51% quorum required
(define-constant PROPOSAL-DEPOSIT u500000) ;; 0.5 STX deposit to create proposal

;; Data Variables
(define-data-var contract-paused bool false)
(define-data-var next-proposal-id uint u1)
(define-data-var treasury-balance uint u0)
(define-data-var total-voting-power uint u0)

;; Data Maps
(define-map proposals
  { proposal-id: uint }
  {
    proposer: principal,
    title: (string-ascii 64),
    description: (string-utf8 256),
    proposal-type: (string-ascii 16),
    amount: uint,
    recipient: (optional principal),
    created-at: uint,
    voting-ends: uint,
    votes-for: uint,
    votes-against: uint,
    executed: bool,
    canceled: bool
  })

(define-map votes
  { proposal-id: uint, voter: principal }
  {
    vote: bool,
    voting-power: uint,
    timestamp: uint
  })

(define-map members
  { member: principal }
  {
    voting-power: uint,
    participation-score: uint,
    rewards-earned: uint,
    last-active: uint
  })

(define-map proposal-deposits
  { proposal-id: uint }
  { depositor: principal, amount: uint, returned: bool })

(define-map treasury-allocations
  { allocation-type: (string-ascii 32) }
  { allocated: uint, spent: uint, remaining: uint })

;; Authorization Functions
(define-private (is-contract-owner)
  (is-eq tx-sender CONTRACT-OWNER))

(define-private (is-member (user principal))
  (is-some (map-get? members { member: user })))

(define-private (contract-not-paused)
  (not (var-get contract-paused)))

(define-private (get-voting-power (member principal))
  (default-to u0 (get voting-power (map-get? members { member: member }))))

;; Member Management
(define-public (register-member (voting-power uint))
  (begin
    (asserts! (contract-not-paused) ERR-PAUSED)
    (asserts! (> voting-power u0) ERR-INVALID-AMOUNT)
    (asserts! (not (is-member tx-sender)) ERR-UNAUTHORIZED)
    
    (map-set members
      { member: tx-sender }
      {
        voting-power: voting-power,
        participation-score: u0,
        rewards-earned: u0,
        last-active: stacks-block-height
      })
    
    (var-set total-voting-power (+ (var-get total-voting-power) voting-power))
    (ok voting-power)))

(define-public (update-voting-power (member principal) (new-power uint))
  (begin
    (asserts! (is-contract-owner) ERR-UNAUTHORIZED)
    (asserts! (is-member member) ERR-NOT-MEMBER)
    
    (let ((member-data (unwrap! (map-get? members { member: member }) ERR-NOT-MEMBER)))
      (let ((old-power (get voting-power member-data)))
        (map-set members
          { member: member }
          (merge member-data { voting-power: new-power }))
        
        (var-set total-voting-power 
          (+ (- (var-get total-voting-power) old-power) new-power))
        
        (ok new-power)))))

;; Proposal Management
(define-public (create-proposal 
    (title (string-ascii 64))
    (description (string-utf8 256))
    (proposal-type (string-ascii 16))
    (amount uint)
    (recipient (optional principal)))
  (begin
    (asserts! (contract-not-paused) ERR-PAUSED)
    (asserts! (is-member tx-sender) ERR-NOT-MEMBER)
    
    ;; Require deposit to prevent spam
    (try! (stx-transfer? PROPOSAL-DEPOSIT tx-sender (as-contract tx-sender)))
    
    (let ((proposal-id (var-get next-proposal-id))
          (voting-ends (+ stacks-block-height VOTING-DURATION)))
      
      (map-set proposals
        { proposal-id: proposal-id }
        {
          proposer: tx-sender,
          title: title,
          description: description,
          proposal-type: proposal-type,
          amount: amount,
          recipient: recipient,
          created-at: stacks-block-height,
          voting-ends: voting-ends,
          votes-for: u0,
          votes-against: u0,
          executed: false,
          canceled: false
        })
      
      (map-set proposal-deposits
        { proposal-id: proposal-id }
        { depositor: tx-sender, amount: PROPOSAL-DEPOSIT, returned: false })
      
      (var-set next-proposal-id (+ proposal-id u1))
      (ok proposal-id))))

(define-public (cancel-proposal (proposal-id uint))
  (let ((proposal-data (unwrap! (map-get? proposals { proposal-id: proposal-id }) ERR-PROPOSAL-NOT-FOUND)))
    (begin
      (asserts! (or (is-eq tx-sender (get proposer proposal-data)) (is-contract-owner)) ERR-UNAUTHORIZED)
      (asserts! (not (get executed proposal-data)) ERR-PROPOSAL-EXECUTED)
      (asserts! (< stacks-block-height (get voting-ends proposal-data)) ERR-VOTING-ENDED)
      
      (map-set proposals
        { proposal-id: proposal-id }
        (merge proposal-data { canceled: true }))
      
      ;; Return deposit
      (let ((deposit-data (unwrap! (map-get? proposal-deposits { proposal-id: proposal-id }) ERR-PROPOSAL-NOT-FOUND)))
        (if (not (get returned deposit-data))
          (begin
            (map-set proposal-deposits
              { proposal-id: proposal-id }
              (merge deposit-data { returned: true }))
            (as-contract (stx-transfer? (get amount deposit-data) tx-sender (get depositor deposit-data))))
          (ok true)))))

;; Voting
(define-public (cast-vote (proposal-id uint) (support bool))
  (let ((proposal-data (unwrap! (map-get? proposals { proposal-id: proposal-id }) ERR-PROPOSAL-NOT-FOUND))
        (voter-power (get-voting-power tx-sender)))
    (begin
      (asserts! (contract-not-paused) ERR-PAUSED)
      (asserts! (is-member tx-sender) ERR-NOT-MEMBER)
      (asserts! (> voter-power u0) ERR-INSUFFICIENT-VOTES)
      (asserts! (< stacks-block-height (get voting-ends proposal-data)) ERR-VOTING-ENDED)
      (asserts! (not (get canceled proposal-data)) ERR-PROPOSAL-NOT-FOUND)
      (asserts! (is-none (map-get? votes { proposal-id: proposal-id, voter: tx-sender })) ERR-ALREADY-VOTED)
      
      ;; Record vote
      (map-set votes
        { proposal-id: proposal-id, voter: tx-sender }
        {
          vote: support,
          voting-power: voter-power,
          timestamp: stacks-block-height
        })
      
      ;; Update proposal vote counts
      (if support
        (map-set proposals
          { proposal-id: proposal-id }
          (merge proposal-data { votes-for: (+ (get votes-for proposal-data) voter-power) }))
        (map-set proposals
          { proposal-id: proposal-id }
          (merge proposal-data { votes-against: (+ (get votes-against proposal-data) voter-power) })))
      
      ;; Update member participation
      (let ((member-data (unwrap! (map-get? members { member: tx-sender }) ERR-NOT-MEMBER)))
        (map-set members
          { member: tx-sender }
          (merge member-data { 
            participation-score: (+ (get participation-score member-data) u1),
            last-active: stacks-block-height
          })))
      
      (ok voter-power))))

;; Proposal Execution
(define-public (execute-proposal (proposal-id uint))
  (let ((proposal-data (unwrap! (map-get? proposals { proposal-id: proposal-id }) ERR-PROPOSAL-NOT-FOUND)))
    (begin
      (asserts! (>= stacks-block-height (get voting-ends proposal-data)) ERR-VOTING-ACTIVE)
      (asserts! (not (get executed proposal-data)) ERR-PROPOSAL-EXECUTED)
      (asserts! (not (get canceled proposal-data)) ERR-PROPOSAL-NOT-FOUND)
      
      (let ((total-votes (+ (get votes-for proposal-data) (get votes-against proposal-data)))
            (required-quorum (/ (* (var-get total-voting-power) MIN-QUORUM) u100)))
        
        ;; Check quorum
        (asserts! (>= total-votes required-quorum) ERR-INSUFFICIENT-VOTES)
        
        ;; Check if proposal passed
        (if (> (get votes-for proposal-data) (get votes-against proposal-data))
          (begin
            ;; Execute proposal based on type
            (try! (execute-by-type proposal-data))
            
            ;; Mark as executed
            (map-set proposals
              { proposal-id: proposal-id }
              (merge proposal-data { executed: true }))
            
            ;; Return deposit to proposer
            (let ((deposit-data (unwrap! (map-get? proposal-deposits { proposal-id: proposal-id }) ERR-PROPOSAL-NOT-FOUND)))
              (if (not (get returned deposit-data))
                (begin
                  (map-set proposal-deposits
                    { proposal-id: proposal-id }
                    (merge deposit-data { returned: true }))
                  (as-contract (stx-transfer? (get amount deposit-data) tx-sender (get depositor deposit-data))))
                (ok true)))
          
          ;; Proposal failed, keep deposit as penalty
          (begin
            (map-set proposals
              { proposal-id: proposal-id }
              (merge proposal-data { executed: true }))
            (ok false)))))))

;; Private function to execute different proposal types
(define-private (execute-by-type (proposal-data (tuple 
    (proposer principal) (title (string-ascii 64)) (description (string-utf8 256))
    (proposal-type (string-ascii 16)) (amount uint) (recipient (optional principal))
    (created-at uint) (voting-ends uint) (votes-for uint) (votes-against uint)
    (executed bool) (canceled bool))))
  (let ((prop-type (get proposal-type proposal-data))
        (amount (get amount proposal-data)))
    (if (is-eq prop-type "treasury")
      (match (get recipient proposal-data)
        recipient-addr
          (if (<= amount (var-get treasury-balance))
            (begin
              (var-set treasury-balance (- (var-get treasury-balance) amount))
              (try! (as-contract (stx-transfer? amount tx-sender recipient-addr)))
              (ok true))
            (err ERR-INSUFFICIENT-BALANCE))
        (err ERR-INVALID-AMOUNT))
      (ok true))      ;; Other proposal types can be added here
      (ok true)))

;; Treasury Management
(define-public (deposit-treasury (amount uint))
  (begin
    (asserts! (contract-not-paused) ERR-PAUSED)
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
    (var-set treasury-balance (+ (var-get treasury-balance) amount))
    
    (ok amount)))

(define-public (allocate-budget (allocation-type (string-ascii 32)) (amount uint))
  (begin
    (asserts! (is-contract-owner) ERR-UNAUTHORIZED)
    (asserts! (<= amount (var-get treasury-balance)) ERR-INSUFFICIENT-BALANCE)
    
    (map-set treasury-allocations
      { allocation-type: allocation-type }
      { allocated: amount, spent: u0, remaining: amount })
    
    (ok amount)))

;; Reward System
(define-public (distribute-participation-rewards)
  (begin
    (asserts! (is-contract-owner) ERR-UNAUTHORIZED)
    
    (let ((reward-pool (/ (var-get treasury-balance) u50))) ;; 2% of treasury
      (if (> reward-pool u0)
        (begin
          ;; This would iterate through active members and distribute rewards
          ;; For simplicity, we'll just update the treasury
          (var-set treasury-balance (- (var-get treasury-balance) reward-pool))
          (ok reward-pool))
        (ok u0)))))

;; Administrative Functions
(define-public (pause-contract)
  (begin
    (asserts! (is-contract-owner) ERR-UNAUTHORIZED)
    (var-set contract-paused true)
    (ok true)))

(define-public (unpause-contract)
  (begin
    (asserts! (is-contract-owner) ERR-UNAUTHORIZED)
    (var-set contract-paused false)
    (ok true)))

(define-public (emergency-withdraw (amount uint) (recipient principal))
  (begin
    (asserts! (is-contract-owner) ERR-UNAUTHORIZED)
    (asserts! (<= amount (var-get treasury-balance)) ERR-INSUFFICIENT-BALANCE)
    
    (var-set treasury-balance (- (var-get treasury-balance) amount))
    (as-contract (stx-transfer? amount tx-sender recipient))))

;; Read-Only Functions
(define-read-only (get-proposal (proposal-id uint))
  (map-get? proposals { proposal-id: proposal-id }))

(define-read-only (get-vote (proposal-id uint) (voter principal))
  (map-get? votes { proposal-id: proposal-id, voter: voter }))

(define-read-only (get-member-info (member principal))
  (map-get? members { member: member }))

(define-read-only (get-treasury-allocation (allocation-type (string-ascii 32)))
  (map-get? treasury-allocations { allocation-type: allocation-type }))

(define-read-only (get-governance-stats)
  {
    total-proposals: (- (var-get next-proposal-id) u1),
    treasury-balance: (var-get treasury-balance),
    total-voting-power: (var-get total-voting-power),
    contract-paused: (var-get contract-paused)
  })

(define-read-only (get-proposal-status (proposal-id uint))
  (match (map-get? proposals { proposal-id: proposal-id })
    proposal-data
      (let ((total-votes (+ (get votes-for proposal-data) (get votes-against proposal-data)))
            (required-quorum (/ (* (var-get total-voting-power) MIN-QUORUM) u100)))
        {
          voting-active: (< stacks-block-height (get voting-ends proposal-data)),
          votes-for: (get votes-for proposal-data),
          votes-against: (get votes-against proposal-data),
          total-votes: total-votes,
          quorum-reached: (>= total-votes required-quorum),
          passing: (> (get votes-for proposal-data) (get votes-against proposal-data)),
          executed: (get executed proposal-data),
          canceled: (get canceled proposal-data)
        })
    {
      voting-active: false,
      votes-for: u0,
      votes-against: u0,
      total-votes: u0,
      quorum-reached: false,
      passing: false,
      executed: false,
      canceled: false
    }))

(define-read-only (has-voted (proposal-id uint) (voter principal))
  (is-some (map-get? votes { proposal-id: proposal-id, voter: voter })))

(define-read-only (calculate-quorum-requirement)
  (/ (* (var-get total-voting-power) MIN-QUORUM) u100))

(define-read-only (get-member-participation (member principal))
  (match (map-get? members { member: member })
    member-data
      {
        participation-score: (get participation-score member-data),
        voting-power: (get voting-power member-data),
        rewards-earned: (get rewards-earned member-data),
        last-active: (get last-active member-data),
        participation-rate: (if (> (get participation-score member-data) u0)
                              (/ (* (get participation-score member-data) u100) 
                                 (- (var-get next-proposal-id) u1))
                              u0)
      }
    {
      participation-score: u0,
      voting-power: u0,
      rewards-earned: u0,
      last-active: u0,
      participation-rate: u0
    }))
