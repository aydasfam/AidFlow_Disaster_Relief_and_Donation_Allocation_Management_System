# AidFlow

Disaster Relief & Donation Allocation Management System.
Final project (Lab 3) for Database Systems I, Haliç University, Fall 2026.

AidFlow records in-kind donations, keeps a central stock ledger, tracks the urgent
needs of disaster areas, reserves and ships goods to those needs, and records what
was actually distributed to people. Every relief item can be traced from the donor
and donation line, through stock movement and allocation, to the shipment line and
the final distribution record.

> **Warning:** `sql/01_schema.sql` is destructive. It **drops all existing AidFlow
> tables, views, procedures and triggers and deletes all existing AidFlow data**
> before rebuilding the database. Use it only on a development/test database, and
> take a backup first if the data matters.

## Repository structure

```
sql/
  01_schema.sql        17 tables, 2 views, 4 check procedures + triggers (DESTRUCTIVE reset)
  02_seed.sql          sample data (fictional people and organisations)
  03_queries.sql       report queries Q1-Q10 and transactions T1-T2
  04_error_tests.sql   statements that must fail (constraint and business-rule proofs)
app/
  app.py               Streamlit client application
  requirements.txt     Python dependencies
```

## Requirements

- MySQL Server 8.4 (8.0.16 or newer also works; CHECK constraints need 8.0.16+)
- MySQL Workbench
- Python 3.10 or newer
- Python packages: `streamlit`, `mysql-connector-python`, `pandas`
  (tested with Streamlit 1.68; an older Streamlit may not support `width="stretch"`)

## Setup

### 1. Database

Open MySQL Workbench, connect to your local server and run the files **in this order**:

| Order | File | What it does |
|---|---|---|
| 1 | `sql/01_schema.sql` | Creates the `aidflow` database, tables, views, procedures and triggers. **Deletes existing AidFlow data.** |
| 2 | `sql/02_seed.sql` | Loads the sample data. Run only on the empty tables created by step 1. |
| 3 | `sql/03_queries.sql` | (Optional) Runs the report queries. T1 adds one allocation; T2 recalculates need statuses. |
| 4 | `sql/04_error_tests.sql` | (Optional) Statements that are expected to fail. |

Running 01 and then 02 again resets the database to its initial state.

`04_error_tests.sql` must be run on fresh seed data. Run the statements one at a time
to see each error, or all at once from the command line:

```
mysql -u root -p --force aidflow < sql/04_error_tests.sql
```

Every statement is rejected, so the file does not change any data.

### 2. Application

```
cd app
pip install -r requirements.txt
streamlit run app.py
```

The browser opens at http://localhost:8501. Enter the MySQL password on the first
screen. The password is not stored in the code or in this repository.

Connection settings can be changed with environment variables:

| Variable | Default |
|---|---|
| `AIDFLOW_DB_HOST` | `localhost` |
| `AIDFLOW_DB_PORT` | `3306` |
| `AIDFLOW_DB_USER` | `root` |
| `AIDFLOW_DB_NAME` | `aidflow` |
| `AIDFLOW_DB_PASSWORD` | asked on the login screen |

For anything beyond a local demo, use a dedicated MySQL user with rights only on the
`aidflow` database instead of `root`.

## Database design

### Main tables

| Area | Table | Purpose |
|---|---|---|
| Geography | `Districts` | City districts. A district name is unique within a city. |
| | `DisasterAreas` | One incident (earthquake, flood …) inside one district. |
| People | `Donors` | Individuals and organisations that give goods. |
| | `Volunteers` | Registered volunteers, each in one district; `Active` or `Inactive`. |
| Donations | `Donations` | Header of one receipt of goods from a donor. |
| | `DonationItems` | Lines of a donation: item, quantity and condition. |
| | `InventoryItems` | Catalogue of goods with their unit. Has no stock column. |
| Stock and needs | `StockMovements` | Append-only stock ledger: `IN`, `OUT`, `ADJUST_IN`, `ADJUST_OUT`. Stock is calculated from it. |
| | `UrgentNeeds` | An item and quantity requested by a disaster area, with priority and status. |
| | `Allocations` | Quantity committed to a need. The item comes from the need. |
| Logistics | `Shipments` | Header of one shipment to a disaster area. |
| | `ShipmentItems` | Lines of a shipment; each line carries exactly one allocation. |
| Volunteers | `VolunteerNotifications` | Record of who was called for a need, on which channel. |
| | `VolunteerResponses` | A volunteer's answer (`Available` / `Unavailable`) to one need. |
| | `DistributionTasks` | Work in a disaster area: `Distribution`, `Unloading`, `Sorting` or `Other`. |
| | `VolunteerAssignments` | Which volunteer works on which task (M:N). |
| Last mile | `DistributionRecords` | Quantity actually handed out to people from a delivered shipment line. |

Two views calculate values that change with every transaction, so they are never
stored as columns:

| View | Calculation |
|---|---|
| `v_stock` | `on_hand` = IN + ADJUST_IN − OUT − ADJUST_OUT; `reserved` = Approved allocations not yet shipped; `available` = on_hand − reserved |
| `v_unmet_needs` | `allocated` = Approved + Shipped allocations; `distributed` = sum of distribution records; `remaining` = requested − distributed |

### Main relationships

```
Districts 1──* DisasterAreas 1──* UrgentNeeds 1──* Allocations 1──0..1 ShipmentItems 1──* DistributionRecords
Districts 1──* Volunteers                  Shipments 1──* ShipmentItems
Donors 1──* Donations 1──* DonationItems ──1 StockMovements (IN)        ShipmentItems 1──0..1 StockMovements (OUT)
InventoryItems 1──* DonationItems / UrgentNeeds / StockMovements
DisasterAreas 1──* Shipments / DistributionTasks
Volunteers *──* DistributionTasks   (through VolunteerAssignments)
Volunteers *──* UrgentNeeds         (through VolunteerNotifications and VolunteerResponses)
```

- `Allocations` and `ShipmentItems` do **not** store `item_id`. The item is always
  reached through `allocation → need → UrgentNeeds.item_id`, so a line can never name a
  different item than its need.
- An allocation can appear on **at most one** shipment line (`UNIQUE(allocation_id)`).
- A task linked to a shipment must be in the same disaster area (composite foreign
  key `(shipment_id, disaster_area_id)`).
- The header/line structure of `Donations`/`DonationItems` and
  `Shipments`/`ShipmentItems` is kept on purpose.
- All historical relationships use `ON DELETE RESTRICT`: history is kept, not deleted.

### Status meanings

**Allocation status** (the same rule is used in the views, the queries and the app):

| Status | Meaning |
|---|---|
| `Proposed` | Tentative. Not counted as allocated and reserves no stock. |
| `Approved` | Confirmed. Counted as allocated and reserves stock. |
| `Shipped` | Confirmed. No longer reserved, because the stock left with an OUT movement. |
| `Cancelled` | Ignored in every calculation. Allocations are cancelled, never deleted. |

**Urgent need status** (calculated from distributed quantity only):

| Status | Meaning |
|---|---|
| `Open` | Nothing distributed yet. |
| `PartiallyFulfilled` | Some quantity distributed, less than requested. |
| `Fulfilled` | Distributed quantity ≥ requested quantity. |
| `Closed` | Closed manually by a coordinator. Automatic updates never change it. |

A need is **not** fulfilled because goods were allocated, shipped or delivered to the
area. Only distribution records count.

### Business rules

| Rule | Description | Enforced by |
|---|---|---|
| BR-01 | A district name is unique within a city | UNIQUE |
| BR-02 | Each disaster area belongs to one district | NOT NULL foreign key, CHECK |
| BR-03 | A donation belongs to one donor and has item lines | Foreign keys |
| BR-04 | Only `New`/`Good` donated goods enter stock | Application (no IN movement for `Damaged`/`Expired`) |
| BR-05 | Stock corrections are new ledger rows, never edits | `ADJUST_IN`/`ADJUST_OUT` movements, UNIQUE source lines |
| BR-06 | All quantities are positive | CHECK |
| BR-07 | A need belongs to a valid disaster area and item | Foreign keys, CHECK |
| BR-08 | Confirmed allocations ≤ requested quantity | Trigger + app transaction |
| BR-09 | An approved allocation must fit the available stock | Trigger + app transaction |
| BR-10 | An allocation is shipped at most once | `UNIQUE(allocation_id)` |
| BR-11 | A shipment line creates at most one OUT movement, for its own item and quantity | UNIQUE + trigger |
| BR-12 | Dispatched/delivered shipments have their timestamps and receiver | CHECK |
| BR-13 | Volunteers have a phone and a valid status; e-mail is unique | NOT NULL, CHECK, UNIQUE |
| BR-14 | A response is `Available` or `Unavailable` | CHECK |
| BR-15 | A volunteer answers a need only once | UNIQUE |
| BR-16 | A volunteer is notified once per need and channel | UNIQUE |
| BR-17 | A volunteer is assigned to a task only once | UNIQUE |
| BR-18 | Referenced history cannot be deleted | `ON DELETE RESTRICT` |
| BR-19 | Distributed quantity ≤ shipped quantity | Trigger + app transaction |
| BR-20 | A need is fulfilled only by distributed goods; `Closed` is never overwritten | `v_unmet_needs`, app, query T2 |
| BR-21 | Only `Distribution` tasks can record a distribution | Trigger + app task picker |
| BR-22 | Distribution only from a `Delivered` shipment | Trigger + app |
| BR-23 | Task and shipment belong to the same disaster area | Composite foreign key + trigger + app |
| BR-24 | `Proposed` allocations are not confirmed | Views, queries, app, trigger |
| BR-25 | Stock never becomes negative | Trigger + app transaction |
| BR-26/27 | Allocation and shipment line always use the need's item | `item_id` removed from both tables |
| BR-28 | Available volunteers are only `Active` volunteers | Q8, dashboard |

Row-level rules use declarative constraints. Rules that need a sum over several rows
or a value from another table cannot be a CHECK constraint, so they are enforced by
four procedures (`sp_check_allocation`, `sp_check_shipment_item`,
`sp_check_stock_movement`, `sp_check_distribution`) called from `BEFORE` triggers.
They lock the parent row with `SELECT ... FOR UPDATE`, so two sessions cannot pass the
same check at the same time, and they protect the data even when it is written
outside the application. A broken rule raises error **1644** with the rule number in
the message.

### Notifications are simulated

The **Volunteer Calls** page creates `VolunteerNotifications` records for the active
volunteers of the need's district. AidFlow **does not send real SMS or e-mail**
messages; the records show who should be contacted and on which channel.

## Application pages

| Page | Operations | Tables |
|---|---|---|
| Dashboard | Read (KPIs, stock chart, unmet needs) | v_stock, v_unmet_needs |
| Donors | Create, Read, Update, Delete; contributions per donor and item | Donors, Donations, DonationItems |
| Donations | Create (one transaction), Read | Donations, DonationItems, StockMovements |
| Disaster Areas | Create, Read, Update | DisasterAreas, Districts |
| Urgent Needs | Create, Read, Update, manual close | UrgentNeeds, v_unmet_needs |
| Allocations | Propose, Approve, Read, Cancel | Allocations (transaction + `SELECT ... FOR UPDATE`) |
| Shipments | Create, Dispatch, Receive, Delete; shipment lines | Shipments, ShipmentItems, StockMovements |
| Volunteers | Create, Read, Update, Delete | Volunteers, Districts |
| Volunteer Calls | Create (simulated notifications), Read | VolunteerNotifications, VolunteerResponses |
| Distribution | Create, Read, Update | DistributionTasks, VolunteerAssignments, DistributionRecords, UrgentNeeds |

Phone numbers and e-mails are masked in lists by default. The **Show contact
details** switch in the sidebar shows them in full.

## MySQL errors handled by the application

| Code | Meaning | How to trigger it in the app |
|---|---|---|
| 1062 | Duplicate entry (UNIQUE) | Register a volunteer with an e-mail that already exists, or record a second response of the same volunteer to the same need |
| 1451 | Parent row cannot be deleted (FOREIGN KEY) | Delete donor #1, or delete a shipment that has item lines |
| 1452 | Referenced row does not exist (FOREIGN KEY) | Shown by `04_error_tests.sql` (E6, E12) |
| 3819 | CHECK constraint violated | Save a donation with quantity 0, or confirm a receipt without a name |
| 1048 | Column cannot be null (NOT NULL) | Add a donor with an empty name |
| 1644 | Business rule raised by a trigger | Shown by `04_error_tests.sql` (E13–E24). The app checks the same rules first and shows them as "Business rule" messages, for example distributing more than is left on a shipment line |

## Squad

Masume Nisa Aydaş, Zeynep Kırıcı, Sude Akpınar, Rayhana Belkhiria
