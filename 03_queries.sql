-- =====================================================================
-- AidFlow  |  03_queries.sql
-- Key queries for the report and the live demo. Every statement runs
-- without error on the seed data (run 01_schema.sql and 02_seed.sql first).
--
-- Allocation status rule used everywhere:
--   confirmed allocation = status IN ('Approved','Shipped')
--   Proposed and Cancelled are never counted (BR-24).
-- =====================================================================
USE aidflow;

-- Q1. Current stock per item (on hand / reserved / available)
--     reserved = Approved allocations not yet shipped
SELECT * FROM v_stock ORDER BY item_name;

-- Q2. Unmet needs, most urgent first
--     remaining = requested - DISTRIBUTED (not allocated, not shipped)
SELECT *
FROM v_unmet_needs
WHERE remaining > 0
  AND status <> 'Closed'
ORDER BY FIELD(priority, 'Critical', 'High', 'Medium', 'Low'), remaining DESC;

-- Q3. Full traceability: which goods went to which area, and how much
--     reached people. The item is reached through
--     shipment line -> allocation -> need -> item (multi-table JOIN).
SELECT s.shipment_id,
       d.district_name,
       da.incident_name,
       si.allocation_id,
       a.need_id,
       i.item_name,
       si.quantity_shipped,
       COALESCE(SUM(dr.quantity_distributed), 0) AS distributed,
       s.shipment_status,
       s.received_by
FROM Shipments s
JOIN DisasterAreas  da ON da.disaster_area_id = s.disaster_area_id
JOIN Districts      d  ON d.district_id       = da.district_id
JOIN ShipmentItems  si ON si.shipment_id      = s.shipment_id
JOIN Allocations    a  ON a.allocation_id     = si.allocation_id
JOIN UrgentNeeds    n  ON n.need_id           = a.need_id
JOIN InventoryItems i  ON i.item_id           = n.item_id
LEFT JOIN DistributionRecords dr ON dr.shipment_item_id = si.shipment_item_id
GROUP BY s.shipment_id, d.district_name, da.incident_name, si.allocation_id, a.need_id,
         i.item_name, si.shipment_item_id, si.quantity_shipped, s.shipment_status, s.received_by
ORDER BY s.shipment_id, i.item_name;

-- Q4. Donation summary per donor AND item (accepted lines only).
--     Different goods (blankets, water boxes, kits ...) are never added
--     together: each item is shown separately with its own unit.
SELECT dn.donor_id,
       dn.full_name,
       dn.donor_type,
       i.item_name,
       i.default_unit                AS unit,
       COUNT(DISTINCT d.donation_id) AS donations,
       SUM(di.quantity)              AS total_quantity
FROM Donors dn
JOIN Donations      d  ON d.donor_id     = dn.donor_id AND d.status = 'Received'
JOIN DonationItems  di ON di.donation_id = d.donation_id
                      AND di.item_condition IN ('New', 'Good')
JOIN InventoryItems i  ON i.item_id      = di.item_id
GROUP BY dn.donor_id, dn.full_name, dn.donor_type, i.item_id, i.item_name, i.default_unit
ORDER BY dn.full_name, i.item_name;

-- Q5. Stock ledger of one item with a running balance (window function)
SELECT movement_id,
       recorded_at,
       movement_type,
       quantity,
       SUM(CASE WHEN movement_type IN ('IN', 'ADJUST_IN') THEN quantity ELSE -quantity END)
         OVER (ORDER BY recorded_at, movement_id) AS balance_after
FROM StockMovements
WHERE item_id = 2
ORDER BY recorded_at, movement_id;

-- Q6. Active volunteers in the district of a need who have not answered yet
SELECT n.need_id, v.volunteer_id, v.full_name, v.phone
FROM UrgentNeeds n
JOIN DisasterAreas da ON da.disaster_area_id = n.disaster_area_id
JOIN Volunteers    v  ON v.district_id = da.district_id
                     AND v.registration_status = 'Active'
LEFT JOIN VolunteerResponses r ON r.need_id = n.need_id
                              AND r.volunteer_id = v.volunteer_id
WHERE n.need_id = 4
  AND r.response_id IS NULL;

-- Q7. Volunteers per task, by assignment status
SELECT t.task_id,
       t.task_type,
       t.task_description,
       t.task_status,
       COALESCE(SUM(va.assignment_status = 'Accepted'), 0) AS accepted,
       COALESCE(SUM(va.assignment_status = 'Assigned'), 0) AS waiting,
       COALESCE(SUM(va.assignment_status = 'Declined'), 0) AS declined
FROM DistributionTasks t
LEFT JOIN VolunteerAssignments va ON va.task_id = t.task_id
GROUP BY t.task_id, t.task_type, t.task_description, t.task_status;

-- Q8. AVAILABLE volunteers per district (aggregate + subquery).
--     Purpose: staffing. Only ACTIVE volunteers are available, so inactive
--     registrations are not counted (BR-28). The subquery shows whether the
--     district has an active disaster area (local help) or not (volunteers
--     that could be redeployed). Kadıköy does not appear: its only
--     volunteer is Inactive.
SELECT d.district_name,
       COUNT(v.volunteer_id) AS available_volunteers,
       CASE WHEN d.district_id IN (SELECT district_id FROM DisasterAreas WHERE status = 'Active')
            THEN 'Yes' ELSE 'No' END AS has_active_disaster_area
FROM Districts d
JOIN Volunteers v ON v.district_id = d.district_id
                 AND v.registration_status = 'Active'
GROUP BY d.district_id, d.district_name
ORDER BY available_volunteers DESC, d.district_name;

-- Q9. Need fulfilment by disaster area and item (CTE + aggregation)
--     requested vs confirmed allocation vs actually distributed
WITH need_totals AS (
    SELECT incident_name, item_name, requested_quantity, allocated, distributed
    FROM v_unmet_needs
    WHERE status <> 'Closed'
)
SELECT incident_name,
       item_name,
       SUM(requested_quantity)                                 AS requested,
       SUM(allocated)                                          AS allocated_confirmed,
       SUM(distributed)                                        AS distributed,
       SUM(requested_quantity) - SUM(distributed)              AS remaining,
       ROUND(100 * SUM(distributed) / SUM(requested_quantity), 1) AS fulfilled_pct
FROM need_totals
GROUP BY incident_name, item_name
ORDER BY incident_name, fulfilled_pct;

-- Q10. Shipment performance: preparation and transit time, ranked
--      (CTE + window function)
WITH shipment_times AS (
    SELECT s.shipment_id,
           da.incident_name,
           s.shipment_status,
           TIMESTAMPDIFF(MINUTE, s.created_at,    s.dispatched_at) AS prep_minutes,
           TIMESTAMPDIFF(MINUTE, s.dispatched_at, s.received_at)   AS transit_minutes
    FROM Shipments s
    JOIN DisasterAreas da ON da.disaster_area_id = s.disaster_area_id
    WHERE s.dispatched_at IS NOT NULL
)
SELECT shipment_id,
       incident_name,
       shipment_status,
       prep_minutes,
       transit_minutes,
       RANK() OVER (ORDER BY prep_minutes)          AS prep_rank,
       ROUND(AVG(prep_minutes) OVER (), 1)          AS avg_prep_minutes
FROM shipment_times
ORDER BY prep_rank, shipment_id;

-- =====================================================================
-- T1. Safe allocation (BR-08, BR-09, BR-24): transaction + row locks
--     Allocates @qty to a need only if the need is open and both the
--     available stock and the unallocated part of the need are large
--     enough. Only Approved/Shipped allocations count as allocated; the
--     Proposed allocation of need 5 is ignored. The item is taken from
--     the need. A second coordinator running the same code waits at
--     FOR UPDATE. (The triggers check the same rules for every writer.)
-- =====================================================================
SET @need_id = 5;
SET @qty     = 50;

START TRANSACTION;

SELECT item_id, requested_quantity, status
  INTO @item_id, @requested, @need_status
FROM UrgentNeeds
WHERE need_id = @need_id
FOR UPDATE;

SELECT item_id INTO @locked_item
FROM InventoryItems
WHERE item_id = @item_id
FOR UPDATE;

SELECT available INTO @available FROM v_stock WHERE item_id = @item_id;

SELECT COALESCE(SUM(allocated_quantity), 0) INTO @already_allocated
FROM Allocations
WHERE need_id = @need_id AND status IN ('Approved', 'Shipped');

INSERT INTO Allocations (need_id, allocated_quantity, status, approved_by)
SELECT @need_id, @qty, 'Approved', 'Deniz Arslan'
WHERE @need_status IN ('Open', 'PartiallyFulfilled')
  AND @qty <= @available
  AND @qty <= @requested - @already_allocated;

SELECT ROW_COUNT() AS rows_inserted,          -- 1 = allocated, 0 = rejected
       @available  AS available_before,
       CAST(@requested - @already_allocated AS DECIMAL(10,2)) AS unallocated_before;

COMMIT;

-- =====================================================================
-- T2. Recalculate need status from DISTRIBUTED quantity (BR-20)
--     Open = nothing distributed, PartiallyFulfilled = some, Fulfilled =
--     distributed >= requested. A manually Closed need is never changed.
--     The application runs the same rule after each distribution record.
-- =====================================================================
UPDATE UrgentNeeds n
LEFT JOIN (
    SELECT a.need_id, SUM(dr.quantity_distributed) AS distributed
    FROM DistributionRecords dr
    JOIN ShipmentItems si ON si.shipment_item_id = dr.shipment_item_id
    JOIN Allocations   a  ON a.allocation_id     = si.allocation_id
    GROUP BY a.need_id
) x ON x.need_id = n.need_id
SET n.status = CASE
                 WHEN COALESCE(x.distributed, 0) = 0                THEN 'Open'
                 WHEN x.distributed >= n.requested_quantity         THEN 'Fulfilled'
                 ELSE 'PartiallyFulfilled'
               END
WHERE n.status <> 'Closed';

SELECT need_id, requested_quantity, distributed, status FROM v_unmet_needs ORDER BY need_id;
