# Payment Web Screen: How to Build It and How the Payment Flows

This guide shows how to add a one-page web UI where a user enters a **payer account**, a **payee account** and an **amount**, and how that screen reaches the payment backend through the API Gateway.

Everything below was checked against the code in this repository (gateway routes, `PaymentController`, `PaymentOrchestratorService`, `init-keycloak.sh`). Items that are not in the code today are listed in [Section 9](#9-gaps-to-know-about).

---

## 1. What the user sees

| Field | Maps to | Rule (from `PaymentRequest`) |
|---|---|---|
| Debitor (payer) account | `payerAccountId` | Required. **A UUID**, not a bank-style number. |
| Creditor (payee) account | `payeeAccountId` | Required. A UUID. |
| Amount | `amount` | Required, at least `0.01`. |
| Currency | `currency` | Required, 3 uppercase letters (`INR`, `USD`). |

After pressing **Pay**, the screen shows the `status` and `message` returned by the backend.

---

## 2. Architecture

```mermaid
flowchart LR
    U[User browser<br/>payment.html] -->|1. login: POST /token| KC[Keycloak :8090<br/>realm payment-platform]
    U -->|2. POST /api/v1/payments<br/>Bearer JWT + Idempotency-Key| NG[nginx :3000<br/>serves page, proxies /api]
    NG --> GW[API Gateway :8080<br/>JWT check + rate limit]
    GW -->|route payment-service| PS[Payment Service :8083<br/>saga orchestrator]
    PS -->|Feign| FS[Fraud Service :8082]
    PS -->|Feign debit / credit| AS[Account Service :8081]
    PS --> PDB[(payment_db)]
    PS -->|outbox| K[[Kafka]]
    K --> NS[Notification Service]
    K --> TH[Transaction History Service]
```

Why nginx sits in front: the gateway has **no CORS configuration**, so a page served from another origin (for example `localhost:3000`) cannot call it directly from the browser. nginx serves the page and forwards `/api/*` to the gateway on the same origin, so no CORS is needed. Keycloak already allows origins `http://localhost:*` (`webOrigins` in `init-keycloak.sh`), so the page can call it directly.

---

## 3. Functional flow

1. The user opens the page and signs in. Local test users are `test-user` and `admin-user`, with password `password123` unless `TEST_USER_PASSWORD` was changed.
2. The user enters payer account, payee account, amount and currency, then presses **Pay**.
3. The browser creates a unique `Idempotency-Key` for this submission.
4. The request goes through the gateway to the payment service.
5. The payment service runs the saga **synchronously**: save, fraud check, debit, credit.
6. The response arrives with the final status. The screen displays it.
7. In the background, an event is published to Kafka. The notification and transaction-history services consume it. The history screen can show it a few seconds later.

### Payment statuses the screen can receive

| `status` | Meaning | Source |
|---|---|---|
| `COMPLETED` | Fraud approved, payer debited, payee credited. `message` = "Payment successful". | `PaymentOrchestratorService` |
| `REJECTED_BY_FRAUD` | Fraud service said REJECT. `message` holds the reasons. | same |
| `FAILED` | Any exception, such as an unknown account, insufficient funds or a downstream timeout. `message` is the error text. | same |
| `INITIATED` | Only seen if you read it mid-flight with `GET /api/v1/payments/{id}`. | same |

Important: the endpoint returns **HTTP 202 for COMPLETED, FAILED and REJECTED_BY_FRAUD alike**. The screen must read `status` in the body. It must not treat 202 as success.

---

## 4. Technical sequence

```mermaid
sequenceDiagram
    autonumber
    actor User
    participant UI as Browser (payment.html)
    participant KC as Keycloak :8090
    participant NG as nginx :3000
    participant GW as API Gateway :8080
    participant PS as Payment Service :8083
    participant FS as Fraud Service :8082
    participant AS as Account Service :8081
    participant DB as payment_db
    participant K as Kafka

    User->>UI: Sign in
    UI->>KC: POST /realms/payment-platform/protocol/openid-connect/token<br/>(client_id=payment-api, grant_type=password)
    KC-->>UI: access_token (JWT)

    User->>UI: Enter payer, payee, amount, Pay
    UI->>NG: POST /api/v1/payments<br/>Authorization: Bearer JWT<br/>Idempotency-Key: uuid
    NG->>GW: forward (same path and headers)
    GW->>GW: JwtAuthenticationFilter: verify signature and expiry (Keycloak JWKS)
    GW->>GW: RateLimitFilter: per-user limit (429 if exceeded)
    GW->>PS: route payment-service, adds X-User-Id and X-User-Roles

    PS->>DB: findByIdempotencyKey
    alt key already used
        PS-->>GW: existing payment (no new money movement)
    else new key
        PS->>DB: insert payment status=INITIATED
        PS->>FS: POST /api/v1/risk/evaluate
        alt REJECT
            FS-->>PS: REJECT + reasons
            PS->>DB: status=REJECTED_BY_FRAUD, outbox payment.failed
        else APPROVE
            FS-->>PS: APPROVE
            PS->>AS: POST /accounts/{payer}/debit (referenceId = paymentId)
            PS->>AS: POST /accounts/{payee}/credit (referenceId = paymentId)
            PS->>DB: status=COMPLETED, outbox payment.completed
        end
    end
    PS-->>GW: 202 {paymentId, status, message}
    GW-->>NG: 202 + body
    NG-->>UI: 202 + body
    UI-->>User: show status and message
    DB-->>K: OutboxPublisher polls and publishes (async)
```

### What each hop does

| Hop | Component | Responsibility |
|---|---|---|
| 1 | Browser | Collects input, gets a token, sends JSON, shows the result |
| 2 | nginx | Serves the static page. Proxies `/api/` to the gateway (same origin, no CORS) |
| 3 | API Gateway | Matches `/api/v1/payments/**`, validates the JWT, applies rate limiting, forwards to payment-service |
| 4 | Payment Service | Idempotency check, saga, persistence, outbox event |
| 5 | Fraud Service | Risk score and APPROVE/REJECT (the README example rejects amounts over 10,000) |
| 6 | Account Service | Debit and credit ledger entries. `referenceId` = paymentId makes them safe to repeat |
| 7 | Kafka consumers | Notification and history read model, **after** the response is sent |

Security note: the gateway blocks external calls to `/api/v1/accounts/*/debit`, `/credit` and `/api/v1/risk/**` with 403. Only payment-service can call them, so the UI cannot move money without going through the saga.

---

## 5. Request and response

**Request**

```http
POST /api/v1/payments
Authorization: Bearer <access_token>
Idempotency-Key: 6f1c0d52-8d8a-4a77-9a5e-0d2f6a1b9c11
Content-Type: application/json

{
  "payerAccountId": "11111111-1111-1111-1111-111111111111",
  "payeeAccountId": "22222222-2222-2222-2222-222222222222",
  "amount": 100.00,
  "currency": "INR"
}
```

**Responses** (body is `PaymentResponse`: `paymentId`, `status`, `message`)

| HTTP | When | Body |
|---|---|---|
| 202 | Processed (any final status) | `{"paymentId":"…","status":"COMPLETED","message":"Payment successful"}` |
| 202 | Fraud rejection | `{"paymentId":"…","status":"REJECTED_BY_FRAUD","message":"<reasons>"}` |
| 202 | Business or downstream failure | `{"paymentId":"…","status":"FAILED","message":"<error>"}` |
| 400 | Bean validation failed (bad UUID, amount below 0.01, currency not 3 capitals) or `Idempotency-Key` header missing | Spring error body |
| 401 | No token, bad token or expired token | empty |
| 429 | Rate limit exceeded | empty |

**Retry rule:** if the network drops, resend with the **same** `Idempotency-Key`. The service returns the original payment and does not charge twice. Create a **new** key only when the user starts a new payment.

---

## 6. How to build it

### 6.1 Prerequisites

Start the platform (`docker-compose up`, or the local start scripts). Check that Keycloak is on `8090`, the gateway on `8080` and payment-service on `8083`. The payer and payee accounts must exist. Create them with:

```bash
# Allowed without a JWT (see JwtAuthenticationFilter)
curl -X POST http://localhost:8080/api/v1/accounts/11111111-1111-1111-1111-111111111111
curl -X POST http://localhost:8080/api/v1/accounts/22222222-2222-2222-2222-222222222222
```

The payer needs enough balance. Check how balances are funded in your seed data. I did not find a "deposit" endpoint in the controller, only create, debit, credit and balance.

### 6.2 Files

```
payment-ui/
├── index.html      # the screen
└── nginx.conf      # serves index.html, proxies /api to the gateway
```

### 6.3 `payment-ui/index.html`

```html
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <title>Make a Payment</title>
  <style>
    body { font-family: sans-serif; max-width: 420px; margin: 40px auto; }
    label { display: block; margin-top: 12px; }
    input, select, button { width: 100%; padding: 8px; box-sizing: border-box; }
    button { margin-top: 16px; }
    #result { margin-top: 20px; padding: 12px; border-radius: 4px; display: none; }
    .ok { background: #d9f7d9; } .bad { background: #fde0e0; } .warn { background: #fff3cd; }
  </style>
</head>
<body>
  <h2>Make a Payment</h2>

  <section id="login">
    <label>Username <input id="user" value="test-user"></label>
    <label>Password <input id="pass" type="password"></label>
    <button id="loginBtn">Sign in</button>
  </section>

  <form id="payForm" style="display:none">
    <label>Debitor (payer) account ID <input id="payer" required></label>
    <label>Creditor (payee) account ID <input id="payee" required></label>
    <label>Amount <input id="amount" type="number" step="0.01" min="0.01" required></label>
    <label>Currency
      <select id="currency"><option>INR</option><option>USD</option><option>EUR</option></select>
    </label>
    <button id="payBtn" type="submit">Pay</button>
  </form>

  <div id="result"></div>

<script>
  const KEYCLOAK_TOKEN_URL =
    "http://localhost:8090/realms/payment-platform/protocol/openid-connect/token";
  let token = null;
  let idempotencyKey = null;   // reused only when the same payment is retried

  const show = (cls, text) => {
    const r = document.getElementById("result");
    r.className = cls; r.style.display = "block"; r.textContent = text;
  };

  document.getElementById("loginBtn").onclick = async () => {
    const body = new URLSearchParams({
      client_id: "payment-api",
      grant_type: "password",
      username: user.value,
      password: pass.value
    });
    const res = await fetch(KEYCLOAK_TOKEN_URL, { method: "POST", body });
    if (!res.ok) return show("bad", "Login failed");
    token = (await res.json()).access_token;
    login.style.display = "none";
    payForm.style.display = "block";
  };

  payForm.onsubmit = async (e) => {
    e.preventDefault();
    payBtn.disabled = true;
    // New key per new payment. Kept after a network error so a retry is safe.
    idempotencyKey = idempotencyKey || crypto.randomUUID();

    try {
      const res = await fetch("/api/v1/payments", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "Authorization": "Bearer " + token,
          "Idempotency-Key": idempotencyKey
        },
        body: JSON.stringify({
          payerAccountId: payer.value.trim(),
          payeeAccountId: payee.value.trim(),
          amount: Number(amount.value),
          currency: currency.value
        })
      });

      if (res.status === 401) return show("bad", "Session expired. Sign in again.");
      if (res.status === 429) return show("warn", "Too many requests. Try again shortly.");
      if (res.status === 400) return show("bad", "Please check the account IDs, amount and currency.");

      const data = await res.json();
      idempotencyKey = null;   // payment reached a final answer; next click is a new payment
      if (data.status === "COMPLETED")
        show("ok", `Payment ${data.paymentId} completed.`);
      else if (data.status === "REJECTED_BY_FRAUD")
        show("bad", `Rejected by fraud check: ${data.message}`);
      else
        show("bad", `Payment ${data.status}: ${data.message || ""}`);
    } catch (err) {
      show("warn", "Network error. Press Pay again to retry safely (same Idempotency-Key).");
    } finally {
      payBtn.disabled = false;
    }
  };
</script>
</body>
</html>
```

### 6.4 `payment-ui/nginx.conf`

```nginx
server {
  listen 3000;

  location / {
    root /usr/share/nginx/html;
    index index.html;
  }

  # Same-origin proxy to the API Gateway. No CORS needed in the browser.
  location /api/ {
    proxy_pass http://host.docker.internal:8080;   # use http://api-gateway-service:8080 inside compose
    proxy_set_header Host $host;
    proxy_set_header Authorization $http_authorization;
    proxy_set_header Idempotency-Key $http_idempotency_key;
  }
}
```

### 6.5 Run it

```bash
docker run --rm -p 3000:3000 \
  -v "$PWD/payment-ui/index.html:/usr/share/nginx/html/index.html:ro" \
  -v "$PWD/payment-ui/nginx.conf:/etc/nginx/conf.d/default.conf:ro" \
  nginx:alpine
```

Open `http://localhost:3000`, sign in, and submit a payment.

---

## 7. Check it without the UI

```bash
TOKEN=$(curl -s -X POST \
  http://localhost:8090/realms/payment-platform/protocol/openid-connect/token \
  -d client_id=payment-api -d grant_type=password \
  -d username=test-user -d password=password123 | jq -r .access_token)

curl -i -X POST http://localhost:8080/api/v1/payments \
  -H "Authorization: Bearer $TOKEN" \
  -H "Idempotency-Key: demo-1" \
  -H "Content-Type: application/json" \
  -d '{"payerAccountId":"11111111-1111-1111-1111-111111111111","payeeAccountId":"22222222-2222-2222-2222-222222222222","amount":100.00,"currency":"INR"}'
```

Repeat the last command with the same key. The `paymentId` stays the same and no second debit happens.

Read the status later with `GET /api/v1/payments/{paymentId}`. Read the history with `GET /api/v1/transactions/account/{accountId}` (eventually consistent, a few seconds behind).

---

## 8. Deploying on AWS

The Terraform in `infrastructure/terraform` puts the gateway behind the ALB. For the UI you have two simple options:

- **S3 + CloudFront** for `index.html`, with a CloudFront behavior that forwards `/api/*` to the ALB. This keeps one origin and needs no CORS.
- Serve the page from a small container on ECS.

Also change `KEYCLOAK_TOKEN_URL` to the public Keycloak URL, and add that origin to the Keycloak client `webOrigins` and `redirectUris`. They are currently `http://localhost:*` only.

---

## 9. Gaps to know about

1. **Account IDs are UUIDs.** The API has no bank-style account numbers. If you want those, the account service needs a lookup from number to UUID.
2. **No CORS on the gateway.** That is why the guide proxies through nginx. The alternative is adding a CORS config to `GatewayConfig`/`SecurityConfig`.
3. **HTTP 202 for every outcome.** The UI must read `status`. Returning 4xx/5xx for `FAILED` or `REJECTED_BY_FRAUD` would need a backend change.
4. **Password grant is for local learning only.** The browser sends the user's password to Keycloak. For production use the Authorization Code flow with PKCE. The `payment-api` client is currently a public client with direct grants enabled.
5. **No ownership check.** The gateway forwards `X-User-Id`, but payment-service does not verify that the payer account belongs to that user. Any signed-in user can pay from any account UUID. Add that check before real use.
6. **Token issuer.** The gateway is configured with `KEYCLOAK_ISSUER_URI`. Get the token from the same Keycloak host name the gateway expects (`localhost:8090` locally), or validation can fail.
7. **Funding.** I found no endpoint to add an opening balance. Confirm how your test accounts get money.
