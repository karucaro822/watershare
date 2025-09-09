;; Irrigation Manager Contract
;; Manages shared water pumps and usage tracking for agricultural communities

;; Constants
(define-constant CONTRACT-OWNER tx-sender)
(define-constant ERR-UNAUTHORIZED (err u100))
(define-constant ERR-INVALID-AMOUNT (err u101))
(define-constant ERR-INSUFFICIENT-BALANCE (err u102))
(define-constant ERR-NOT-MEMBER (err u103))
(define-constant ERR-ALREADY-MEMBER (err u104))
(define-constant ERR-PUMP-NOT-FOUND (err u105))
(define-constant ERR-PUMP-INACTIVE (err u106))
(define-constant ERR-INSUFFICIENT-STAKE (err u107))
(define-constant ERR-QUOTA-EXCEEDED (err u108))
(define-constant ERR-PAUSED (err u109))
(define-constant ERR-INVALID-PUMP (err u110))
(define-constant ERR-MAINTENANCE-REQUIRED (err u111))

;; Minimum stake required for membership (in microSTX)
(define-constant MINIMUM-STAKE u1000000) ;; 1 STX
(define-constant WATER-RATE u100) ;; 100 microSTX per gallon
(define-constant MAINTENANCE-FEE-RATE u5) ;; 5% of usage fees

;; Data Variables
(define-data-var contract-paused bool false)
(define-data-var next-pump-id uint u1)
(define-data-var total-members uint u0)
(define-data-var treasury-balance uint u0)
(define-data-var maintenance-fund uint u0)

;; Data Maps
(define-map members
  { member: principal }
  {
    stake: uint,
    total-usage: uint,
    joined-at: uint,
    active: bool,
    quota: uint
  })

(define-map pumps
  { pump-id: uint }
  {
    location: (string-ascii 64),
    capacity: uint,
    status: (string-ascii 16),
    total-usage: uint,
    maintenance-due: uint,
    installation-cost: uint,
    active: bool
  })

(define-map usage-records
  { member: principal, pump-id: uint, period: uint }
  {
    gallons-used: uint,
    cost: uint,
    timestamp: uint
  })

(define-map member-balances
  { member: principal }
  { balance: uint, debt: uint })

(define-map pump-access
  { member: principal, pump-id: uint }
  { authorized: bool, last-access: uint })

;; Authorization Functions
(define-private (is-contract-owner)
  (is-eq tx-sender CONTRACT-OWNER))

(define-private (is-member (user principal))
  (default-to false (get active (map-get? members { member: user }))))

(define-private (contract-not-paused)
  (not (var-get contract-paused)))

;; Member Management
(define-public (join-dao (stake-amount uint))
  (begin
    (asserts! (contract-not-paused) ERR-PAUSED)
    (asserts! (>= stake-amount MINIMUM-STAKE) ERR-INSUFFICIENT-STAKE)
    (asserts! (not (is-member tx-sender)) ERR-ALREADY-MEMBER)
    
    ;; Transfer stake to contract
    (try! (stx-transfer? stake-amount tx-sender (as-contract tx-sender)))
    
    ;; Add member
    (map-set members 
      { member: tx-sender }
      {
        stake: stake-amount,
        total-usage: u0,
        joined-at: stacks-block-height,
        active: true,
        quota: (* stake-amount u10) ;; 10 gallons per microSTX staked
      })
    
    ;; Update treasury
    (var-set treasury-balance (+ (var-get treasury-balance) stake-amount))
    (var-set total-members (+ (var-get total-members) u1))
    
    (ok stake-amount)))

(define-public (increase-stake (additional-amount uint))
  (let ((member-data (unwrap! (map-get? members { member: tx-sender }) ERR-NOT-MEMBER)))
    (begin
      (asserts! (contract-not-paused) ERR-PAUSED)
      (asserts! (get active member-data) ERR-NOT-MEMBER)
      (asserts! (> additional-amount u0) ERR-INVALID-AMOUNT)
      
      ;; Transfer additional stake
      (try! (stx-transfer? additional-amount tx-sender (as-contract tx-sender)))
      
      ;; Update member data
      (let ((new-stake (+ (get stake member-data) additional-amount)))
        (map-set members 
          { member: tx-sender }
          (merge member-data { 
            stake: new-stake,
            quota: (* new-stake u10)
          })))
      
      ;; Update treasury
      (var-set treasury-balance (+ (var-get treasury-balance) additional-amount))
      (ok additional-amount))))

(define-public (leave-dao)
  (let ((member-data (unwrap! (map-get? members { member: tx-sender }) ERR-NOT-MEMBER)))
    (begin
      (asserts! (contract-not-paused) ERR-PAUSED)
      (asserts! (get active member-data) ERR-NOT-MEMBER)
      
      (let ((balance-data (default-to { balance: u0, debt: u0 } 
                           (map-get? member-balances { member: tx-sender })))
            (stake-amount (get stake member-data)))
        
        ;; Check for outstanding debt
        (asserts! (is-eq (get debt balance-data) u0) ERR-INSUFFICIENT-BALANCE)
        
        ;; Deactivate member
        (map-set members 
          { member: tx-sender }
          (merge member-data { active: false }))
        
        ;; Return stake minus any processing fee
        (let ((return-amount (- stake-amount u100000))) ;; 0.1 STX processing fee
          (var-set treasury-balance (- (var-get treasury-balance) return-amount))
          (var-set total-members (- (var-get total-members) u1))
          (as-contract (stx-transfer? return-amount tx-sender tx-sender)))))))

;; Pump Management
(define-public (add-pump (location (string-ascii 64)) (capacity uint) (installation-cost uint))
  (begin
    (asserts! (is-contract-owner) ERR-UNAUTHORIZED)
    (asserts! (contract-not-paused) ERR-PAUSED)
    (asserts! (> capacity u0) ERR-INVALID-AMOUNT)
    
    (let ((pump-id (var-get next-pump-id)))
      (map-set pumps 
        { pump-id: pump-id }
        {
          location: location,
          capacity: capacity,
          status: "active",
          total-usage: u0,
          maintenance-due: (+ stacks-block-height u4320), ;; ~30 days
          installation-cost: installation-cost,
          active: true
        })
      
      (var-set next-pump-id (+ pump-id u1))
      (ok pump-id))))

(define-public (update-pump-status (pump-id uint) (new-status (string-ascii 16)))
  (let ((pump-data (unwrap! (map-get? pumps { pump-id: pump-id }) ERR-PUMP-NOT-FOUND)))
    (begin
      (asserts! (is-contract-owner) ERR-UNAUTHORIZED)
      (asserts! (get active pump-data) ERR-PUMP-INACTIVE)
      
      (map-set pumps 
        { pump-id: pump-id }
        (merge pump-data { status: new-status }))
      
      (ok true))))

(define-public (schedule-maintenance (pump-id uint) (due-date uint))
  (let ((pump-data (unwrap! (map-get? pumps { pump-id: pump-id }) ERR-PUMP-NOT-FOUND)))
    (begin
      (asserts! (is-contract-owner) ERR-UNAUTHORIZED)
      (asserts! (> due-date stacks-block-height) ERR-INVALID-AMOUNT)
      
      (map-set pumps 
        { pump-id: pump-id }
        (merge pump-data { maintenance-due: due-date }))
      
      (ok true))))

;; Water Usage
(define-public (record-usage (pump-id uint) (gallons-used uint))
  (let ((member-data (unwrap! (map-get? members { member: tx-sender }) ERR-NOT-MEMBER))
        (pump-data (unwrap! (map-get? pumps { pump-id: pump-id }) ERR-PUMP-NOT-FOUND)))
    (begin
      (asserts! (contract-not-paused) ERR-PAUSED)
      (asserts! (get active member-data) ERR-NOT-MEMBER)
      (asserts! (get active pump-data) ERR-PUMP-INACTIVE)
      (asserts! (is-eq (get status pump-data) "active") ERR-MAINTENANCE-REQUIRED)
      (asserts! (> gallons-used u0) ERR-INVALID-AMOUNT)
      
      ;; Check quota
      (let ((new-usage (+ (get total-usage member-data) gallons-used)))
        (asserts! (<= new-usage (get quota member-data)) ERR-QUOTA-EXCEEDED)
        
        ;; Calculate cost
        (let ((usage-cost (* gallons-used WATER-RATE))
              (maintenance-fee (* usage-cost MAINTENANCE-FEE-RATE))
              (total-cost (+ usage-cost (/ maintenance-fee u100))))
          
          ;; Record usage
          (map-set usage-records
            { member: tx-sender, pump-id: pump-id, period: stacks-block-height }
            {
              gallons-used: gallons-used,
              cost: total-cost,
              timestamp: stacks-block-height
            })
          
          ;; Update member usage
          (map-set members
            { member: tx-sender }
            (merge member-data { total-usage: new-usage }))
          
          ;; Update pump usage
          (map-set pumps
            { pump-id: pump-id }
            (merge pump-data { 
              total-usage: (+ (get total-usage pump-data) gallons-used)
            }))
          
          ;; Update balances
          (let ((balance-data (default-to { balance: u0, debt: u0 }
                               (map-get? member-balances { member: tx-sender }))))
            (map-set member-balances
              { member: tx-sender }
              { 
                balance: (get balance balance-data),
                debt: (+ (get debt balance-data) total-cost)
              }))
          
          ;; Add to maintenance fund
          (var-set maintenance-fund (+ (var-get maintenance-fund) (/ maintenance-fee u100)))
          
          (ok total-cost))))))

(define-public (pay-water-bill (amount uint))
  (let ((balance-data (default-to { balance: u0, debt: u0 }
                       (map-get? member-balances { member: tx-sender }))))
    (begin
      (asserts! (is-member tx-sender) ERR-NOT-MEMBER)
      (asserts! (> amount u0) ERR-INVALID-AMOUNT)
      (asserts! (<= amount (get debt balance-data)) ERR-INVALID-AMOUNT)
      
      ;; Transfer payment to contract
      (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
      
      ;; Update debt
      (map-set member-balances
        { member: tx-sender }
        {
          balance: (+ (get balance balance-data) amount),
          debt: (- (get debt balance-data) amount)
        })
      
      ;; Add to treasury
      (var-set treasury-balance (+ (var-get treasury-balance) amount))
      
      (ok amount))))

;; Pump Access Control
(define-public (grant-pump-access (member principal) (pump-id uint))
  (begin
    (asserts! (is-contract-owner) ERR-UNAUTHORIZED)
    (asserts! (is-member member) ERR-NOT-MEMBER)
    (asserts! (is-some (map-get? pumps { pump-id: pump-id })) ERR-PUMP-NOT-FOUND)
    
    (map-set pump-access
      { member: member, pump-id: pump-id }
      { authorized: true, last-access: stacks-block-height })
    
    (ok true)))

(define-public (revoke-pump-access (member principal) (pump-id uint))
  (begin
    (asserts! (is-contract-owner) ERR-UNAUTHORIZED)
    
    (map-set pump-access
      { member: member, pump-id: pump-id }
      { authorized: false, last-access: stacks-block-height })
    
    (ok true)))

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

(define-public (withdraw-maintenance-fund (amount uint) (recipient principal))
  (begin
    (asserts! (is-contract-owner) ERR-UNAUTHORIZED)
    (asserts! (<= amount (var-get maintenance-fund)) ERR-INSUFFICIENT-BALANCE)
    
    (var-set maintenance-fund (- (var-get maintenance-fund) amount))
    (as-contract (stx-transfer? amount tx-sender recipient))))

;; Read-Only Functions
(define-read-only (get-member-info (member principal))
  (map-get? members { member: member }))

(define-read-only (get-pump-info (pump-id uint))
  (map-get? pumps { pump-id: pump-id }))

(define-read-only (get-usage-record (member principal) (pump-id uint) (period uint))
  (map-get? usage-records { member: member, pump-id: pump-id, period: period }))

(define-read-only (get-member-balance (member principal))
  (map-get? member-balances { member: member }))

(define-read-only (has-pump-access (member principal) (pump-id uint))
  (default-to false (get authorized (map-get? pump-access { member: member, pump-id: pump-id }))))

(define-read-only (get-contract-stats)
  {
    total-members: (var-get total-members),
    treasury-balance: (var-get treasury-balance),
    maintenance-fund: (var-get maintenance-fund),
    paused: (var-get contract-paused),
    next-pump-id: (var-get next-pump-id)
  })

(define-read-only (get-member-quota-status (member principal))
  (match (map-get? members { member: member })
    member-data {
      quota: (get quota member-data),
      used: (get total-usage member-data),
      remaining: (- (get quota member-data) (get total-usage member-data)),
      utilization: (if (> (get quota member-data) u0)
                     (/ (* (get total-usage member-data) u100) (get quota member-data))
                     u0)
    }
    { quota: u0, used: u0, remaining: u0, utilization: u0 }))

(define-read-only (calculate-water-cost (gallons uint))
  (let ((base-cost (* gallons WATER-RATE))
        (maintenance-fee (/ (* base-cost MAINTENANCE-FEE-RATE) u100)))
    (+ base-cost maintenance-fee)))

(define-read-only (pump-needs-maintenance (pump-id uint))
  (match (map-get? pumps { pump-id: pump-id })
    pump-data (>= stacks-block-height (get maintenance-due pump-data))
    false))
