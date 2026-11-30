# Orders → Salesforce: Order Status Integration

Orders is a system outside Salesforce. Each time an order changes status, Orders sends Salesforce a short message, called an **event**. Salesforce checks that the message is real and updates the order. It then asks Orders for the details the message doesn't include: amount, participant, order lines and account name.

The result: a customer experience (CX) user opens an Account and sees its orders and their status, without leaving Salesforce.

```
Orders ──sends a signed event──▶ /services/apexrest/orders/events     OrdersEventResource
                                   │
                                   ├─ is the signature right?  no → 401               OrdersSignatureVerifier
                                   ├─ skip repeats and old events, update status, log  OrderEventService
                                   └─ answer 200 { applied, duplicate, stale, ignored }
                                          │ after everything is saved
                                          ▼
                        OrderSyncJob ──asks for the details──▶ Orders API      OrdersApiClient
                                          │
                                          ▼
                      Account ◀── Order__c ◀── Order_Line__c
                                     ▲
                                     └── Order_Event__c (the log of events)
```

## Words used here

| Word | What it means |
|---|---|
| **Event** | A message from Orders saying that an order changed status |
| **Endpoint** | The web address in Salesforce where Orders sends its events |
| **API** | The way one system asks another for data. The Orders API is where Salesforce asks for order details. |
| **Signature** | A code sent with each event that proves it came from Orders and wasn't changed on the way |
| **Secret** | A password that only Orders and Salesforce know. It is used to make and check signatures. |
| **Token** | A key that a system shows to be let in |
| **Background job** | Work that Salesforce does on its own shortly after, so nobody has to wait for it. In Apex this is a *Queueable*. |
| **Spec** | The Orders document that describes the API and the events |

## What is in this project

| Path (under `force-app/main/default/`) | What it does |
|---|---|
| `classes/OrdersEventResource.cls` | The endpoint. Receives events, has the signature checked, and sends back the answer. |
| `classes/OrdersSignatureVerifier.cls` | Checks that the signature is right. |
| `classes/OrderEventService.cls` | Reads each event and decides what to do: duplicate, stale, ignored or applied. Can handle many events at once. |
| `classes/OrderSyncJob.cls` | Background job. Gets order details and account names from the Orders API. |
| `classes/OrdersApiClient.cls` | Makes the calls to the Orders API. It only reads data. |
| `classes/JsonConverter.cls` | Turns dates and amounts from Orders into values Salesforce can use. |
| `objects/Order__c`, `Order_Line__c` | The orders and their lines. |
| `objects/Order_Event__c` | The log of events: what came in and what we did with it. Repeats are not logged again. |
| `objects/Account/fields` | Three extra Account fields: `External_Id__c` (the account's id in Orders), `Friendly_Id__c` and `Updated_At__c`. |
| `objects/Orders_Settings__c` | Holds the secret. Its value is entered after deploying and is never stored in git. |
| `namedCredentials`, `externalCredentials` | `Orders_API`: the web address and token for the Orders API. |
| `permissionsets/Orders_Access` | For people who view orders. They can read the event log but not change it. |
| `permissionsets/Orders_Integration` | For the Salesforce user that Orders logs in as. Gives access to the endpoint and to the Orders API. |
| `layouts/` | Page layouts: orders show on the Account; lines and events show on the order. |
| `scripts/` (top folder of the project) | Scripts to run the demo, reset it, and set the secret. |

## How it works and why

![Diagram: Orders sends events to Salesforce, Salesforce checks and saves them, and a background job asks the Orders API for the details](image.png)

### What we save in Salesforce

Events carry only the new status and some ids. The spec lets us choose how to handle the rest (amount, participant, lines, account name).

**Choice: keep a copy of everything in Salesforce, and refresh it after each event.**

- **The status comes from the event.** It is saved right away, before we answer Orders.
- **The details come from the Orders API.** `OrderSyncJob` gets them shortly after and saves them in `Order__c`, `Order_Line__c` and `Account`.

**Why keep a copy instead of asking Orders each time someone opens a page:**

- **It is what the CX lead asked for:** "I want all of the order data in Salesforce, so my team never has to leave it." With a copy, orders also work in reports, list views, search and automation.
- **It still works when Orders is down.** The Account page doesn't depend on Orders being up or fast.
- **It makes fewer calls.** Orders allows 60 calls per minute. We call only when something changed, not each time a page is opened.

**The downside:** the copy can be a little out of date. If a detail changes in Orders and no event is sent, we won't see it until the next event for that order. A regular catch-up job would fix this (see *What I left out on purpose*).

### Why I didn't use Salesforce's own Order object

Salesforce comes with its own `Order` and `OrderItem` objects. They are made for selling products, and these orders are different:

- **Lines would need products.** Each `OrderItem` needs a product, a price, a quantity and a price list. Our lines are payments, such as a `rollover` with an amount. We would have to make up fake products.
- **The statuses don't fit.** In the standard object, each status must count as *Draft* or *Activated*, and most fields are locked once an order is activated. Our orders change status up to six times and must stay open to updates.
- **It asks for data we don't get,** such as a start date (`EffectiveDate`).
- **The word means something else here.** In a retirement payments business, an "Order" is a money transaction, not a product sale. Using the standard object could also get in the way of Salesforce's sales tools (CPQ or Commerce), if the client has them.

Our own objects (`Order__c`, `Order_Line__c` and `Order_Event__c`) hold just the data we need, and still work with lists, reports and search. The standard Order would be better if Orders sold products with prices and the client already used it.

### Who can call the endpoint

Orders must **log in to Salesforce** before it can send events. It does this as a Salesforce user made only for this job (the *integration user*). The other choice was a page open to anyone (a public Site). I chose the login because:

- **There are two checks.** Salesforce checks who is calling, and the signature proves the message is real. On a public page, the signature would be the only check.
- **There is no guest user.** A public page runs as a "guest" user, and mistakes in guest access often expose data.
- **It gives only the access needed.** The integration user gets only the `Orders_Integration` permission set and API access.

**The downside:** Orders must get a token before it can send events. In a real project I would set this up with an External Client App and the OAuth **client credentials flow**, which lets one system log in to another with no person involved. If Orders can't do that, the same code works behind a public Site. The signature would then be the only check, and the guest user would get access to this one class only.

### How we check the signature

Orders uses the secret to make a code from each message (a method called HMAC-SHA256) and sends it in the `Orders-Signature` header. `OrdersSignatureVerifier` checks that code against the **exact message we received**, before reading anything in it. It uses Salesforce's built-in `Crypto.verifyHMac`.

- **If in doubt, we say no.** We answer **401** if the signature is missing or wrong, the message is empty, or no secret has been set.
- **The secret is never in the code or in git.** It is stored in a protected custom setting (`Orders_Settings__c`) and entered after deploying:
  - deploying again doesn't overwrite it;
  - reading it is fast and doesn't use a database query;
  - only users with the "View All Custom Settings" permission (admins) can read it.

  I didn't use a Named Credential for this secret because Apex can't read a secret back from it. It only adds secrets to calls going *out*, and here we check messages coming *in*.
- **The main code can't make signatures.** Only the demo scripts can.
- **For a real client,** I would choose one of these:
  - check the signature before the message reaches Salesforce, in a gateway that keeps the secret in a secure vault;
  - put the setting in a managed package, which really hides it, and fill in the value during the automatic deployment.

  Either way, I would accept both the old and the new secret for a while, so that changing it doesn't cause events to be rejected.

### Repeated and late events

Orders may send the same event more than once, and events may arrive in the wrong order. Each event gets one of four results:

| Result | When | What we do |
|---|---|---|
| **duplicate** | We already have this event (its `event.id` is in `Order_Event__c`) | Nothing |
| **stale** | The event's time (`occurredAt`) is not newer than the last one we used for that order (`Last_Event_At__c`) | Log it, but don't change the order |
| **ignored** | The signature is right, but we can't use the event: it can't be read, its type is unknown, or its `id`, `occurredAt` or `orderId` is missing | Log it with the reason and the full message |
| **applied** | Everything else | Update the status and `Last_Event_At__c`, and log it |

- **No event is saved twice.** `Event_Id__c` must be unique, so even if two copies arrive at the same moment, only one can be saved.
- **Several events in one request:** for each order we use only the newest one. The others are logged as stale.
- **Two requests for the same order at the same time:** the first one locks the order (`SELECT ... FOR UPDATE`). The second one waits, and then sees what the first one saved. If both try to *create* the same new order, one fails and gets a **503**. Orders sends it again, and this time it is handled as usual.
- **The details follow the same rule.** `OrderSyncJob` uses the status from the API only if its `updatedAt` is newer than `Last_Event_At__c`. After that, any older event that arrives late counts as stale.
- **Why we compare times and not statuses:** the spec says a status never goes back, except that `returned` can come after `sent` or `cleared`. Comparing times covers that case with no special rule.

### What we answer to Orders

If we don't answer with a success code within 10 seconds, Orders tries three more times. Then it **stops sending events** (it suspends the subscription). So we don't reject a real event just because we can't use it:

| Code | When | What Orders does |
|---|---|---|
| **200** (OK) | The signature is right, even if the event is a duplicate, stale or ignored. The answer counts each result, such as `{"ignored":0,"stale":0,"duplicate":0,"applied":1}` (the order may vary). | Nothing more to do |
| **401** (not allowed) | The signature is missing or wrong. This is the only reason we reject an event, as the exercise asks. | Tries again, then stops. This is what we want: either something is set up wrong, or the sender isn't Orders. |
| **503** (try again) | Something unexpected failed, such as waiting too long for a locked order. Nothing is saved. | Tries again. This is safe because of the rules above. |

Ignored events are not lost. `Order_Event__c` keeps the reason and the message, so someone can look into it and send it again.

### How we get the details

This is done by `OrderSyncJob` and `OrdersApiClient`.

- **It runs in the background,** after the event is saved, so Orders never waits for it. Salesforce also doesn't allow calls to another system after saving data in the same step.
- **What it asks for:**
  - `GET /orders/{id}`: amount, participant, dates and lines;
  - `GET /accounts/{id}`: name and friendly id, but **only for accounts we have never asked about** (`Updated_At__c` is empty). Names rarely change, and Orders sends no account events.
- **Lines** are saved with the order id and the line id together (such as `ord_77d1e9:ol_1`), because `ol_1` may exist in many orders. If a line is no longer in Orders, we delete it.
- **Limits:** each job handles up to 20 orders, which is at most 40 calls (Salesforce allows 100). If there are more, another job handles the rest. If Orders says "too many calls" (**429**), the job waits as long as Orders asks in `Retry-After` (between 1 and 10 minutes) and then continues.
- **If a call fails** or takes more than 10 seconds, we log the error and move on. The order keeps its status, and its details are refreshed at its next event.
- **No web address or token in the code.** The `Orders_API` Named Credential holds the address. Its External Credential adds the token to each call, and the token is entered in Setup.

### Handling many events at once

Salesforce limits how much work one request can do. The endpoint accepts one event or a list of events, and the number of database steps stays the same however many there are:

- **Reading (SOQL):** one query on `Order__c` (which also locks the orders), one on `Order_Event__c` to find duplicates, and one on `Account` to find missing accounts.
- **Saving (DML):** one insert of new Accounts, one upsert of orders (update, or create if new), and one insert of log rows. If one of them fails, all are undone.
- **Linking:** records are linked by their Orders id, e.g. `Account__r = new Account(External_Id__c = ...)`, so no extra queries are needed to find Salesforce ids.
- **Background jobs:** at most one per request. The code checks `Limits.getQueueableJobs()` first.

`OrderSyncJob` makes all its calls first and saves afterwards, with one update, one delete and one upsert per object.

### Accounts that are not in Salesforce yet

If an event is for an account we don't have, we create a basic Account. It has the Orders id (`External_Id__c`) and uses `accountFriendlyId` as its name for now. This way no order is lost. `OrderSyncJob` then puts in the real name. Events never rename an Account that already exists.

## Setup

**You need:**
- A free Salesforce **Developer Edition** org (developer.salesforce.com/signup)
- The Salesforce command line tool (`sf`)
- `openssl`, only for Option B of the demo

**Run these commands** to log in, deploy, and give yourself access:

```bash
sf org login web -a orders-dev
sf project deploy start --manifest manifest/package.xml --target-org orders-dev
sf org assign permset --name Orders_Access --name Orders_Integration --target-org orders-dev
```

**Then set these up:**

1. **The secret** (required). Its value is in the Orders API spec. It is left out of this project on purpose. Set it in one of two ways:
   - Go to **Setup → Custom Settings → Orders Settings → Manage → New** (the one for the whole organization) and fill in **Signing Secret**.
   - Or run `scripts/set-signing-secret.sh orders-dev` and type the secret when asked. It won't show on screen. If debug logging is on, the secret will appear in the debug log. Use Setup to avoid that.
2. **The Orders API token** (required to get the details). Go to **Setup → Named Credentials → External Credentials → Orders API → Principals → Orders_Token → Edit**. Add an authentication parameter named **`Token`**. Any value works, as long as it isn't empty.
3. **A test version of the Orders API** (optional). The address `https://orders.example.test/v1` is made up, as the spec says. To see the details filled in, change the URL in the **Orders API** Named Credential to a test (mock) service that returns the spec's sample answers. Without one, the calls fail and the errors are logged, but orders still show their status.

In a real project, Orders would log in as the integration user, with **API Enabled** and the `Orders_Integration` permission set, through an External Client App (see *Who can call the endpoint*).

## Run the demo

### Option A: run a script inside Salesforce (recommended)

The script sends the five sample events from the spec, one at a time, signed the way Orders signs them. It then sends a sixth one that was changed after it was signed, to show that it gets rejected.

```bash
sf apex run --file scripts/apex/simulate-order-events.apex --target-org orders-dev | grep USER_DEBUG
```

This is the result from a real run in a Developer Edition org:

```
Delivery 1 evt_001 order.inProgress -> HTTP 200 {"ignored":0,"stale":0,"duplicate":0,"applied":1}
Delivery 2 evt_002 order.waitingForParticipant -> HTTP 200 {"ignored":0,"stale":0,"duplicate":0,"applied":1}
Delivery 3 evt_001 order.inProgress -> HTTP 200 {"ignored":0,"stale":0,"duplicate":1,"applied":0}
Delivery 4 evt_004 order.sent -> HTTP 200 {"ignored":0,"stale":0,"duplicate":0,"applied":1}
Delivery 5 evt_003 order.cleared -> HTTP 200 {"ignored":0,"stale":0,"duplicate":0,"applied":1}
Delivery 6 (tampered) evt_004 order.returned -> HTTP 401 {"error":"invalid_signature"}
End state: ord_77d1e9=sent, ord_52ab10=cleared, evt_001 logged 1 time(s) -> PASS
```

This is what the spec expects: `ord_77d1e9` is `sent`, `ord_52ab10` is `cleared`, and `evt_001` was used only once.

**See it in Salesforce:**
1. Open the Account **AC-260914-017-2231**. Its **Orders** list shows both orders and their status.
2. Open an order. Its **Order Events** list shows what we did with each event.
3. If you set up a test version of the Orders API, the account name, amounts and lines are filled in a few seconds later.

**If you run it again,** every correctly signed event shows as `duplicate`, because we already have it. To start over:

```bash
sf apex run --file scripts/apex/reset-demo.apex --target-org orders-dev
```

### Option B: send the events from your computer, as Orders would

The five events are in `scripts/payloads/`, numbered in the order of the spec. The script signs each file on your computer with `openssl`, then sends it to the endpoint using your Salesforce login.

```bash
export ORDERS_SECRET='<shared secret from the spec>'
for f in scripts/payloads/*.json; do scripts/simulate-http.sh "$f" orders-dev; done
```

Each one prints the answer code and the count of each result. You can also try:

- **A wrong secret:** `ORDERS_SECRET=wrong scripts/simulate-http.sh scripts/payloads/4-evt_004-sent.json` gives `HTTP 401 {"error":"invalid_signature"}`.
- **An old event:** copy one of the files, give it a new `event.id` and an earlier `occurredAt`, and send it. You get `"stale": 1`, and the order's status doesn't change.
- **An unknown type:** give it a new `event.id`, set `"type": "order.shipped"`, and send it. You get `HTTP 200` with `"ignored": 1`, and the log says *Unsupported event type*.

## Questions I would have asked

| # | Question | What I assumed | Why |
|---|---|---|---|
| 1 | Can two events for the same order have the same time (`occurredAt`)? Does one clock set that time? | No two events for an order share a time. If they do, the one that arrives second counts as stale. | The time is the only thing in the event that tells us which came first. A number that goes up with each event would be safer. If ties can happen, we could use the spec's order of statuses. |
| 2 | There is no `order.created` event. Can the first event for an order have any status? | Yes. Any event creates the order if we don't have it. | In the sample, the first event for a new order is `order.inProgress`. |
| 3 | Should Salesforce enforce the status rules (never go back, except `returned` after `sent` or `cleared`)? | No. Orders decides the status, and Salesforce shows the newest one. | We would be copying rules that belong to Orders, and we could block a real correction. A broken rule should raise an alert, not a rejection. |
| 4 | Is a line id like `ol_1` unique across all orders, or only within its order? | Only within its order, so we save it as `orderId:lineId`. | `ol_1` looks like a simple count inside each order. Used alone, one order's lines could overwrite another's. |
| 5 | Which system is in charge of Accounts? Should orders link to Accounts already in Salesforce that have no Orders id? | Orders is in charge. We match only by the Orders id (`External_Id__c`), and create a basic Account if there is no match. | Rejecting the event would lose data. Matching by name could link an order to the wrong customer. A basic Account is easy to see and merge later. |
| 6 | Do account details change? Is there an event for that? | They rarely change, and there is no event. We ask once, the first time we see the account. | It keeps us under 60 calls per minute. Refreshing from time to time, or an account event, would keep names up to date. |
| 7 | If an event is real but we can't use it, should we reject it or accept it? | Accept it (200), and log it as ignored with the full message. | Rejected events are sent three more times, and then Orders may stop sending. One bad event could stop them all. Someone needs to watch the log, which I would confirm. |
| 8 | If Orders stops sending, how do we start it again? Are the missed events sent again? | Orders can turn it back on, but doesn't resend missed events. | That is why a catch-up job using `GET /accounts/{id}/orders` comes first in the list under *Also left out*. |
| 9 | How does Orders log in to Salesforce: with a token (OAuth client credentials), or only with the signature? | It can get a token. | This decides between requiring a login and using a public Site (see *Who can call the endpoint*). |
| 10 | How are the secret and the token created and changed? Are they different for testing and for real use? | Each environment has its own, and they rarely change. | It decides where we store them (see *How we check the signature*), and whether we must accept two secrets during a change. |
| 11 | How many events per minute at the busiest time, and how many orders per account? | A low to medium number, in line with 60 calls per minute. | It is why we handle events right away, without a Platform Event (see *What I left out on purpose*). |
| 12 | Are amounts always in US dollars? | Yes. We don't save the currency. | A Developer Edition org has one currency. With more, I would turn on multiple currencies and fill in `CurrencyIsoCode`. |
| 13 | What does `event.version` mean, and how will we hear about new versions? | Only `1.0` exists, so we don't use this field. | If a new version changes the message so that we can't read it, the event is logged as ignored, so we would see it. |

## What I left out on purpose

### A Platform Event (a waiting line for events)

**Today,** we handle each event as soon as it arrives: we update the status and write the log. Only the slow part, calling the Orders API, happens later in the background.

```
Orders → endpoint: check signature → handle the event (status, log) → 200
                                     └→ OrderSyncJob (calls the Orders API)
```

Handling an event is quick, well under the 10 seconds Orders allows. Doing it right away means our answer can say exactly what happened (`applied`, `duplicate`, `stale`, `ignored`). It also makes the code easier to follow and fix.

**With many more events, I would add a Platform Event.** This is Salesforce's way of putting messages in a line to be handled a moment later:

```
Orders → endpoint: check signature → put the event in line → 202 (received)
                                           ↓ a moment later, up to 2,000 at a time
               trigger → OrderEventService.process() → OrderSyncJob (calls the Orders API)
```

1. **The Platform Event:** `Order_Status_Event__e`, with one long text field for the message, set to *Publish After Commit* (sent only once everything is saved).
2. **The endpoint** would check the signature, put the event in line, and answer **202**. If that fails, it would answer **503**, and Orders would send it again.
3. **A trigger** (code that runs when events come in) would pass the messages to `OrderEventService`, whose `process()` method stays the same. If something fails for a moment, it would ask Salesforce to try again with `EventBus.RetryableException`, up to 9 times.
4. **A Platform Event Subscriber Config** (a setting) would run the trigger as the integration user. Without it, the trigger runs as a Salesforce system user that can't use the `Orders_API` credential, so the calls would fail.
5. **The demo script** would become two steps, *send* and then *check* a few seconds later.

| What we gain | What it costs |
|---|---|
| We answer quickly even when many events arrive at once | The answer can only say "received"; the results are found in the log |
| Salesforce tries again up to 9 times, on top of Orders' 3 | More pieces: event, trigger, handler, setting |
| Events are handled in large groups, so fewer requests wait for the same order | Problems are harder to find: errors are in the logs, not in the answer |
| | Salesforce has a daily limit on Platform Events, which we would need to watch |

**When I would add it:** if there are too many events to handle right away, if answers get close to 10 seconds, or if we see lock errors (`UNABLE_TO_LOCK_ROW`) on orders with many events. With the number of events this spec suggests, it would add work without a clear benefit.

### Also left out

- **A catch-up job:** a scheduled job using `GET /accounts/{accountId}/orders` to find events we missed, either because Orders had stopped sending or because they were lost on the way.
- **Apex tests:** repeated and late events, the signature check, many events at once (200 or more), and the API calls with a fake Orders API (`HttpCalloutMock`).
