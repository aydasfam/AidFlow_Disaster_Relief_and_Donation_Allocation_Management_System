-- =====================================================================
-- AidFlow: Disaster Relief & Donation Allocation Management System
-- 01_schema.sql  |  MySQL 8.4 (InnoDB, utf8mb4)
-- Creates the database, 17 tables, 2 reporting views, 4 check procedures
-- and the triggers that call them.
--
-- !!! WARNING: THIS SCRIPT IS DESTRUCTIVE !!!
-- It DROPS every existing AidFlow table, view, procedure and trigger and
-- creates them again. Running it on a database that already contains data
-- DELETES ALL EXISTING AIDFLOW DATA. Use it only on a development/test
-- database, and take a backup first if the data matters.
--
-- Run order:  01_schema.sql -> 02_data_seed.sql -> 03_queries.sql
--             -> 04_error_tests.sql
--
-- Final-state changes (see report, section 3):
--   * Allocations.item_id and ShipmentItems.item_id removed. The item is
--     always derived through need_id -> UrgentNeeds.item_id (BR-26, BR-27).
--   * ShipmentItems: UNIQUE(allocation_id) -> an allocation is shipped once (BR-10).
--   * DistributionTasks.shipment_id must be a shipment of the same disaster
--     area (composite foreign key, BR-23).
--   * Allocation statuses: only Approved/Shipped are "confirmed" (BR-24).
--     v_stock reserves only Approved; v_unmet_needs counts Approved+Shipped.
--   * Aggregate / cross-table quantity rules are enforced for EVERY writer
--     by a few narrowly scoped triggers (row-level rules stay as CHECKs).
--     A broken rule raises SQLSTATE 45000 (MySQL error 1644).
-- =====================================================================

CREATE DATABASE IF NOT EXISTS aidflow
  CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
USE aidflow;

SET FOREIGN_KEY_CHECKS = 0;
DROP VIEW  IF EXISTS v_unmet_needs, v_stock;
DROP PROCEDURE IF EXISTS sp_check_allocation;
DROP PROCEDURE IF EXISTS sp_check_shipment_item;
DROP PROCEDURE IF EXISTS sp_check_stock_movement;
DROP PROCEDURE IF EXISTS sp_check_distribution;
-- Triggers are dropped together with their tables.
DROP TABLE IF EXISTS DistributionRecords, VolunteerAssignments, DistributionTasks,
                     VolunteerResponses, VolunteerNotifications, StockMovements,
                     ShipmentItems, Shipments, Allocations, UrgentNeeds,
                     DonationItems, InventoryItems, Donations, Donors,
                     Volunteers, DisasterAreas, Districts;
SET FOREIGN_KEY_CHECKS = 1;

-- ---------------------------------------------------------------------
-- 1. Districts (BR-01)
-- ---------------------------------------------------------------------
CREATE TABLE Districts (
  district_id   INT AUTO_INCREMENT PRIMARY KEY,
  city          VARCHAR(100) NOT NULL,
  district_name VARCHAR(100) NOT NULL,
  CONSTRAINT uq_district UNIQUE (city, district_name)
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- 2. DisasterAreas (BR-02): one incident inside one district
-- ---------------------------------------------------------------------
CREATE TABLE DisasterAreas (
  disaster_area_id INT AUTO_INCREMENT PRIMARY KEY,
  district_id      INT          NOT NULL,
  incident_name    VARCHAR(150) NOT NULL,
  incident_type    VARCHAR(30)  NOT NULL,
  status           VARCHAR(30)  NOT NULL DEFAULT 'Active',
  created_at       DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP,
  CONSTRAINT fk_area_district FOREIGN KEY (district_id)
    REFERENCES Districts(district_id) ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT chk_area_type   CHECK (incident_type IN ('Earthquake','Flood','Fire','Landslide','Other')),
  CONSTRAINT chk_area_status CHECK (status IN ('Active','Closed'))
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- 3. Volunteers (BR-13)
-- ---------------------------------------------------------------------
CREATE TABLE Volunteers (
  volunteer_id        INT AUTO_INCREMENT PRIMARY KEY,
  district_id         INT          NOT NULL,
  full_name           VARCHAR(150) NOT NULL,
  phone               VARCHAR(30)  NOT NULL,
  email               VARCHAR(254) NULL,
  skills              VARCHAR(200) NULL,
  registration_status VARCHAR(20)  NOT NULL DEFAULT 'Active',
  registered_at       DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP,
  CONSTRAINT uq_volunteer_email UNIQUE (email),
  CONSTRAINT fk_vol_district FOREIGN KEY (district_id)
    REFERENCES Districts(district_id) ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT chk_vol_status CHECK (registration_status IN ('Active','Inactive'))
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- 4. Donors
-- ---------------------------------------------------------------------
CREATE TABLE Donors (
  donor_id   INT AUTO_INCREMENT PRIMARY KEY,
  donor_type VARCHAR(30)  NOT NULL,
  full_name  VARCHAR(150) NOT NULL,
  phone      VARCHAR(30)  NULL,
  email      VARCHAR(254) NULL,
  CONSTRAINT chk_donor_type CHECK (donor_type IN ('Individual','Organization'))
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- 5. Donations (BR-03): header of one receipt of goods
-- ---------------------------------------------------------------------
CREATE TABLE Donations (
  donation_id INT AUTO_INCREMENT PRIMARY KEY,
  donor_id    INT          NOT NULL,
  received_at DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP,
  received_by VARCHAR(120) NOT NULL,
  status      VARCHAR(30)  NOT NULL DEFAULT 'Received',
  notes       VARCHAR(500) NULL,
  CONSTRAINT fk_donation_donor FOREIGN KEY (donor_id)
    REFERENCES Donors(donor_id) ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT chk_donation_status CHECK (status IN ('Received','Cancelled'))
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- 6. InventoryItems: catalogue of goods (no stock column, stock is derived)
-- ---------------------------------------------------------------------
CREATE TABLE InventoryItems (
  item_id      INT AUTO_INCREMENT PRIMARY KEY,
  item_name    VARCHAR(150) NOT NULL,
  category     VARCHAR(80)  NOT NULL,
  default_unit VARCHAR(30)  NOT NULL,
  is_active    BOOLEAN      NOT NULL DEFAULT TRUE,
  CONSTRAINT uq_item_name UNIQUE (item_name)
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- 7. DonationItems (BR-03, BR-04, BR-06): lines of a donation
--    "condition" is a reserved word in MySQL, so the column is item_condition.
-- ---------------------------------------------------------------------
CREATE TABLE DonationItems (
  donation_item_id INT AUTO_INCREMENT PRIMARY KEY,
  donation_id      INT           NOT NULL,
  item_id          INT           NOT NULL,
  quantity         DECIMAL(10,2) NOT NULL,
  item_condition   VARCHAR(30)   NOT NULL DEFAULT 'New',
  CONSTRAINT fk_ditem_donation FOREIGN KEY (donation_id)
    REFERENCES Donations(donation_id) ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT fk_ditem_item FOREIGN KEY (item_id)
    REFERENCES InventoryItems(item_id) ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT chk_ditem_qty  CHECK (quantity > 0),
  CONSTRAINT chk_ditem_cond CHECK (item_condition IN ('New','Good','Damaged','Expired'))
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- 8. UrgentNeeds (BR-07, BR-20)
--    Status meaning:
--      Open               - nothing distributed yet
--      PartiallyFulfilled - some quantity distributed, less than requested
--      Fulfilled          - distributed quantity >= requested quantity
--      Closed             - closed manually by a coordinator; automatic
--                           recalculation never changes it
--    Status is derived from DistributionRecords, never from allocation or
--    shipment.
-- ---------------------------------------------------------------------
CREATE TABLE UrgentNeeds (
  need_id            INT AUTO_INCREMENT PRIMARY KEY,
  disaster_area_id   INT           NOT NULL,
  item_id            INT           NOT NULL,
  requested_quantity DECIMAL(10,2) NOT NULL,
  unit               VARCHAR(30)   NOT NULL,
  priority           VARCHAR(20)   NOT NULL DEFAULT 'Medium',
  status             VARCHAR(30)   NOT NULL DEFAULT 'Open',
  created_at         DATETIME      NOT NULL DEFAULT CURRENT_TIMESTAMP,
  CONSTRAINT fk_need_area FOREIGN KEY (disaster_area_id)
    REFERENCES DisasterAreas(disaster_area_id) ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT fk_need_item FOREIGN KEY (item_id)
    REFERENCES InventoryItems(item_id) ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT chk_need_qty    CHECK (requested_quantity > 0),
  CONSTRAINT chk_need_prio   CHECK (priority IN ('Low','Medium','High','Critical')),
  CONSTRAINT chk_need_status CHECK (status IN ('Open','PartiallyFulfilled','Fulfilled','Closed'))
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- 9. Allocations (BR-08, BR-09, BR-24, BR-26): stock committed to a need
--    No item_id: the item is UrgentNeeds.item_id of the need.
--    Status meaning:
--      Proposed  - tentative; not counted as allocated, reserves no stock
--      Approved  - confirmed; counted as allocated and reserves stock
--      Shipped   - confirmed; stock already left through an OUT movement
--      Cancelled - ignored in every calculation
-- ---------------------------------------------------------------------
CREATE TABLE Allocations (
  allocation_id      INT AUTO_INCREMENT PRIMARY KEY,
  need_id            INT           NOT NULL,
  allocated_quantity DECIMAL(10,2) NOT NULL,
  status             VARCHAR(30)   NOT NULL DEFAULT 'Proposed',
  allocated_at       DATETIME      NOT NULL DEFAULT CURRENT_TIMESTAMP,
  approved_by        VARCHAR(120)  NULL,
  CONSTRAINT fk_alloc_need FOREIGN KEY (need_id)
    REFERENCES UrgentNeeds(need_id) ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT chk_alloc_qty    CHECK (allocated_quantity > 0),
  CONSTRAINT chk_alloc_status CHECK (status IN ('Proposed','Approved','Shipped','Cancelled'))
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- 10. Shipments (BR-12)
--     uq_ship_area exists only so DistributionTasks can reference
--     (shipment_id, disaster_area_id) together (BR-23).
-- ---------------------------------------------------------------------
CREATE TABLE Shipments (
  shipment_id      INT AUTO_INCREMENT PRIMARY KEY,
  disaster_area_id INT          NOT NULL,
  shipment_status  VARCHAR(30)  NOT NULL DEFAULT 'Preparing',
  created_at       DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP,
  dispatched_at    DATETIME     NULL,
  received_at      DATETIME     NULL,
  received_by      VARCHAR(120) NULL,
  CONSTRAINT uq_ship_area UNIQUE (shipment_id, disaster_area_id),
  CONSTRAINT fk_ship_area FOREIGN KEY (disaster_area_id)
    REFERENCES DisasterAreas(disaster_area_id) ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT chk_ship_status CHECK (shipment_status IN ('Preparing','Dispatched','Delivered','Cancelled')),
  CONSTRAINT chk_ship_dispatch CHECK (
    shipment_status NOT IN ('Dispatched','Delivered') OR dispatched_at IS NOT NULL),
  CONSTRAINT chk_ship_receipt CHECK (
    shipment_status <> 'Delivered' OR (received_at IS NOT NULL AND received_by IS NOT NULL))
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- 11. ShipmentItems (BR-10, BR-27): lines of a shipment, each tied to an
--     allocation. No item_id: item = allocation -> need -> item.
--     UNIQUE(allocation_id): one allocation can be shipped only once,
--     in any shipment (Allocations 1 : 0..1 ShipmentItems).
-- ---------------------------------------------------------------------
CREATE TABLE ShipmentItems (
  shipment_item_id INT AUTO_INCREMENT PRIMARY KEY,
  shipment_id      INT           NOT NULL,
  allocation_id    INT           NOT NULL,
  quantity_shipped DECIMAL(10,2) NOT NULL,
  CONSTRAINT uq_sitem_allocation UNIQUE (allocation_id),
  CONSTRAINT fk_sitem_shipment FOREIGN KEY (shipment_id)
    REFERENCES Shipments(shipment_id) ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT fk_sitem_alloc FOREIGN KEY (allocation_id)
    REFERENCES Allocations(allocation_id) ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT chk_sitem_qty CHECK (quantity_shipped > 0)
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- 12. StockMovements (BR-05, BR-11, BR-25): append-only stock ledger
--     IN         -> created from one donation line
--     OUT        -> created from one shipment line
--     ADJUST_IN / ADJUST_OUT -> manual correction, no source line
--     The UNIQUE keys stop the same line from moving stock twice.
--     item_id stays here: the ledger is per item and also records
--     adjustments that have no source line.
-- ---------------------------------------------------------------------
CREATE TABLE StockMovements (
  movement_id      INT AUTO_INCREMENT PRIMARY KEY,
  item_id          INT           NOT NULL,
  movement_type    VARCHAR(30)   NOT NULL,
  quantity         DECIMAL(10,2) NOT NULL,
  donation_item_id INT           NULL,
  shipment_item_id INT           NULL,
  recorded_at      DATETIME      NOT NULL DEFAULT CURRENT_TIMESTAMP,
  note             VARCHAR(255)  NULL,
  CONSTRAINT uq_move_donation_item UNIQUE (donation_item_id),
  CONSTRAINT uq_move_shipment_item UNIQUE (shipment_item_id),
  CONSTRAINT fk_move_item FOREIGN KEY (item_id)
    REFERENCES InventoryItems(item_id) ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT fk_move_ditem FOREIGN KEY (donation_item_id)
    REFERENCES DonationItems(donation_item_id) ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT fk_move_sitem FOREIGN KEY (shipment_item_id)
    REFERENCES ShipmentItems(shipment_item_id) ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT chk_move_qty  CHECK (quantity > 0),
  CONSTRAINT chk_move_type CHECK (movement_type IN ('IN','OUT','ADJUST_IN','ADJUST_OUT')),
  CONSTRAINT chk_move_source CHECK (
       (movement_type = 'IN'  AND donation_item_id IS NOT NULL AND shipment_item_id IS NULL)
    OR (movement_type = 'OUT' AND shipment_item_id IS NOT NULL AND donation_item_id IS NULL)
    OR (movement_type IN ('ADJUST_IN','ADJUST_OUT')
        AND donation_item_id IS NULL AND shipment_item_id IS NULL))
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- 13. VolunteerNotifications (BR-16)
--     Notifications are SIMULATED: rows record who should be contacted and
--     on which channel; the application does not send real SMS or e-mail.
-- ---------------------------------------------------------------------
CREATE TABLE VolunteerNotifications (
  notification_id INT AUTO_INCREMENT PRIMARY KEY,
  need_id         INT         NOT NULL,
  volunteer_id    INT         NOT NULL,
  channel         VARCHAR(20) NOT NULL,
  delivery_status VARCHAR(30) NOT NULL DEFAULT 'Pending',
  sent_at         DATETIME    NULL,
  CONSTRAINT uq_notification UNIQUE (need_id, volunteer_id, channel),
  CONSTRAINT fk_notif_need FOREIGN KEY (need_id)
    REFERENCES UrgentNeeds(need_id) ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT fk_notif_vol FOREIGN KEY (volunteer_id)
    REFERENCES Volunteers(volunteer_id) ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT chk_notif_channel CHECK (channel IN ('SMS','EMAIL')),
  CONSTRAINT chk_notif_status  CHECK (delivery_status IN ('Pending','Sent','Failed'))
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- 14. VolunteerResponses (BR-14, BR-15): availability per need
-- ---------------------------------------------------------------------
CREATE TABLE VolunteerResponses (
  response_id  INT AUTO_INCREMENT PRIMARY KEY,
  need_id      INT         NOT NULL,
  volunteer_id INT         NOT NULL,
  response     VARCHAR(20) NOT NULL,
  responded_at DATETIME    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  CONSTRAINT uq_response UNIQUE (need_id, volunteer_id),
  CONSTRAINT fk_resp_need FOREIGN KEY (need_id)
    REFERENCES UrgentNeeds(need_id) ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT fk_resp_vol FOREIGN KEY (volunteer_id)
    REFERENCES Volunteers(volunteer_id) ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT chk_resp_value CHECK (response IN ('Available','Unavailable'))
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- 15. DistributionTasks (BR-21, BR-23)
--     fk_task_shipment_area: when a task is linked to a shipment, the
--     shipment must belong to the SAME disaster area as the task.
--     (shipment_id NULL -> the foreign key is not checked.)
-- ---------------------------------------------------------------------
CREATE TABLE DistributionTasks (
  task_id          INT AUTO_INCREMENT PRIMARY KEY,
  disaster_area_id INT          NOT NULL,
  shipment_id      INT          NULL,
  task_type        VARCHAR(30)  NOT NULL DEFAULT 'Distribution',
  task_description VARCHAR(255) NOT NULL,
  task_status      VARCHAR(30)  NOT NULL DEFAULT 'Planned',
  created_at       DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP,
  CONSTRAINT fk_task_area FOREIGN KEY (disaster_area_id)
    REFERENCES DisasterAreas(disaster_area_id) ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT fk_task_shipment_area FOREIGN KEY (shipment_id, disaster_area_id)
    REFERENCES Shipments(shipment_id, disaster_area_id) ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT chk_task_type   CHECK (task_type IN ('Distribution','Unloading','Sorting','Other')),
  CONSTRAINT chk_task_status CHECK (task_status IN ('Planned','InProgress','Completed','Cancelled'))
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- 16. VolunteerAssignments (BR-17): M:N between volunteers and tasks
-- ---------------------------------------------------------------------
CREATE TABLE VolunteerAssignments (
  assignment_id     INT AUTO_INCREMENT PRIMARY KEY,
  task_id           INT         NOT NULL,
  volunteer_id      INT         NOT NULL,
  assignment_status VARCHAR(30) NOT NULL DEFAULT 'Assigned',
  assigned_at       DATETIME    NOT NULL DEFAULT CURRENT_TIMESTAMP,
  CONSTRAINT uq_assignment UNIQUE (task_id, volunteer_id),
  CONSTRAINT fk_assign_task FOREIGN KEY (task_id)
    REFERENCES DistributionTasks(task_id) ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT fk_assign_vol FOREIGN KEY (volunteer_id)
    REFERENCES Volunteers(volunteer_id) ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT chk_assign_status CHECK (
    assignment_status IN ('Assigned','Accepted','Declined','Completed','Cancelled'))
) ENGINE=InnoDB;

-- ---------------------------------------------------------------------
-- 17. DistributionRecords (BR-19..BR-23): goods actually handed out
-- ---------------------------------------------------------------------
CREATE TABLE DistributionRecords (
  distribution_id      INT AUTO_INCREMENT PRIMARY KEY,
  task_id              INT           NOT NULL,
  shipment_item_id     INT           NOT NULL,
  quantity_distributed DECIMAL(10,2) NOT NULL,
  distributed_at       DATETIME      NOT NULL DEFAULT CURRENT_TIMESTAMP,
  recorded_by          VARCHAR(120)  NULL,
  CONSTRAINT fk_dist_task FOREIGN KEY (task_id)
    REFERENCES DistributionTasks(task_id) ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT fk_dist_sitem FOREIGN KEY (shipment_item_id)
    REFERENCES ShipmentItems(shipment_item_id) ON DELETE RESTRICT ON UPDATE RESTRICT,
  CONSTRAINT chk_dist_qty CHECK (quantity_distributed > 0)
) ENGINE=InnoDB;

-- =====================================================================
-- VIEWS (derived values are never stored as columns)
-- =====================================================================

-- Stock per item:
--   on_hand   = IN + ADJUST_IN - OUT - ADJUST_OUT
--   reserved  = Approved allocations (not yet shipped). Proposed reserves
--               nothing; Shipped is already counted by its OUT movement.
--   available = on_hand - reserved
CREATE VIEW v_stock AS
SELECT i.item_id,
       i.item_name,
       i.default_unit,
       COALESCE(m.on_hand, 0)                            AS on_hand,
       COALESCE(a.reserved, 0)                           AS reserved,
       COALESCE(m.on_hand, 0) - COALESCE(a.reserved, 0)  AS available
FROM InventoryItems i
LEFT JOIN (
    SELECT item_id,
           SUM(CASE WHEN movement_type IN ('IN','ADJUST_IN') THEN quantity
                    ELSE -quantity END) AS on_hand
    FROM StockMovements
    GROUP BY item_id
) m ON m.item_id = i.item_id
LEFT JOIN (
    SELECT n.item_id, SUM(al.allocated_quantity) AS reserved
    FROM Allocations al
    JOIN UrgentNeeds n ON n.need_id = al.need_id
    WHERE al.status = 'Approved'
    GROUP BY n.item_id
) a ON a.item_id = i.item_id;

-- Need fulfilment:
--   allocated   = confirmed allocations (Approved + Shipped, BR-24)
--   distributed = goods actually handed out (BR-20)
--   remaining   = requested - distributed
CREATE VIEW v_unmet_needs AS
SELECT n.need_id,
       da.incident_name,
       d.district_name,
       i.item_name,
       n.priority,
       n.status,
       n.requested_quantity,
       COALESCE(al.allocated, 0)   AS allocated,
       COALESCE(ds.distributed, 0) AS distributed,
       n.requested_quantity - COALESCE(ds.distributed, 0) AS remaining
FROM UrgentNeeds n
JOIN DisasterAreas  da ON da.disaster_area_id = n.disaster_area_id
JOIN Districts      d  ON d.district_id       = da.district_id
JOIN InventoryItems i  ON i.item_id           = n.item_id
LEFT JOIN (
    SELECT need_id, SUM(allocated_quantity) AS allocated
    FROM Allocations
    WHERE status IN ('Approved','Shipped')
    GROUP BY need_id
) al ON al.need_id = n.need_id
LEFT JOIN (
    SELECT a.need_id, SUM(dr.quantity_distributed) AS distributed
    FROM DistributionRecords dr
    JOIN ShipmentItems si ON si.shipment_item_id = dr.shipment_item_id
    JOIN Allocations   a  ON a.allocation_id     = si.allocation_id
    GROUP BY a.need_id
) ds ON ds.need_id = n.need_id;

-- =====================================================================
-- CROSS-TABLE / AGGREGATE RULES
-- A CHECK constraint cannot compare a SUM over several rows or read another
-- table, so these rules are checked by four procedures called from
-- BEFORE triggers. The procedures lock the parent row (SELECT ... FOR UPDATE)
-- so two sessions cannot both pass the same check at the same time.
-- Each broken rule raises SQLSTATE 45000 (MySQL error 1644).
-- =====================================================================
DELIMITER $$

-- Allocations: confirmed total <= requested (BR-08);
--              a newly Approved quantity must be available in stock (BR-09, BR-25).
CREATE PROCEDURE sp_check_allocation(
    IN p_allocation_id INT, IN p_need_id INT,
    IN p_new_qty DECIMAL(10,2), IN p_new_status VARCHAR(30),
    IN p_old_qty DECIMAL(10,2), IN p_old_status VARCHAR(30))
BEGIN
  DECLARE v_requested DECIMAL(10,2);
  DECLARE v_item      INT;
  DECLARE v_lock      INT;
  DECLARE v_confirmed DECIMAL(10,2);
  DECLARE v_available DECIMAL(10,2);
  DECLARE v_extra     DECIMAL(10,2);

  IF p_new_status IN ('Approved','Shipped') THEN
    SELECT requested_quantity, item_id INTO v_requested, v_item
      FROM UrgentNeeds WHERE need_id = p_need_id FOR UPDATE;

    SELECT COALESCE(SUM(allocated_quantity), 0) INTO v_confirmed
      FROM Allocations
     WHERE need_id = p_need_id
       AND status IN ('Approved','Shipped')
       AND allocation_id <> COALESCE(p_allocation_id, 0);

    IF v_confirmed + p_new_qty > v_requested THEN
      SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'BR-08: confirmed allocations would exceed the requested quantity of the need.';
    END IF;
  END IF;

  IF p_new_status = 'Approved' THEN
    -- extra stock this row reserves compared with before
    SET v_extra = p_new_qty - IF(p_old_status = 'Approved', p_old_qty, 0);
    IF v_extra > 0 THEN
      SELECT item_id INTO v_lock FROM InventoryItems WHERE item_id = v_item FOR UPDATE;
      SELECT available INTO v_available FROM v_stock WHERE item_id = v_item;
      IF v_extra > v_available THEN
        SIGNAL SQLSTATE '45000'
          SET MESSAGE_TEXT = 'BR-09: not enough available stock to approve this allocation.';
      END IF;
    END IF;
  END IF;
END$$

-- ShipmentItems: shipped <= allocated; only Approved/Shipped allocations;
--                allocation and shipment in the same disaster area.
CREATE PROCEDURE sp_check_shipment_item(
    IN p_shipment_id INT, IN p_allocation_id INT, IN p_qty DECIMAL(10,2))
BEGIN
  DECLARE v_alloc_qty    DECIMAL(10,2);
  DECLARE v_alloc_status VARCHAR(30);
  DECLARE v_need_area    INT;
  DECLARE v_ship_area    INT;

  SELECT a.allocated_quantity, a.status, n.disaster_area_id
    INTO v_alloc_qty, v_alloc_status, v_need_area
    FROM Allocations a JOIN UrgentNeeds n ON n.need_id = a.need_id
   WHERE a.allocation_id = p_allocation_id FOR UPDATE;

  SELECT disaster_area_id INTO v_ship_area
    FROM Shipments WHERE shipment_id = p_shipment_id;

  IF v_alloc_status NOT IN ('Approved','Shipped') THEN
    SIGNAL SQLSTATE '45000'
      SET MESSAGE_TEXT = 'Only approved allocations can be put on a shipment.';
  END IF;
  IF p_qty > v_alloc_qty THEN
    SIGNAL SQLSTATE '45000'
      SET MESSAGE_TEXT = 'Shipped quantity cannot be greater than the allocated quantity.';
  END IF;
  IF v_need_area <> v_ship_area THEN
    SIGNAL SQLSTATE '45000'
      SET MESSAGE_TEXT = 'The allocation and the shipment belong to different disaster areas.';
  END IF;
END$$

-- StockMovements: stock never negative (BR-25); an OUT movement must be for
-- the item and quantity of its shipment line (BR-11, BR-27).
CREATE PROCEDURE sp_check_stock_movement(
    IN p_item_id INT, IN p_type VARCHAR(30), IN p_qty DECIMAL(10,2),
    IN p_shipment_item_id INT)
BEGIN
  DECLARE v_lock      INT;
  DECLARE v_on_hand   DECIMAL(10,2);
  DECLARE v_line_item INT;
  DECLARE v_line_qty  DECIMAL(10,2);

  IF p_type IN ('OUT','ADJUST_OUT') THEN
    SELECT item_id INTO v_lock FROM InventoryItems WHERE item_id = p_item_id FOR UPDATE;
    SELECT on_hand INTO v_on_hand FROM v_stock WHERE item_id = p_item_id;
    IF p_qty > v_on_hand THEN
      SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'BR-25: stock quantity cannot become negative.';
    END IF;
  END IF;

  IF p_type = 'OUT' THEN
    SELECT n.item_id, si.quantity_shipped INTO v_line_item, v_line_qty
      FROM ShipmentItems si
      JOIN Allocations a ON a.allocation_id = si.allocation_id
      JOIN UrgentNeeds n ON n.need_id = a.need_id
     WHERE si.shipment_item_id = p_shipment_item_id;
    IF v_line_item <> p_item_id OR p_qty <> v_line_qty THEN
      SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'An OUT movement must match the item and quantity of its shipment line.';
    END IF;
  END IF;
END$$

-- DistributionRecords: Distribution task only (BR-21); Delivered shipment only
-- (BR-22); task and shipment in the same area (BR-23); cumulative distributed
-- quantity <= shipped quantity (BR-19).
CREATE PROCEDURE sp_check_distribution(
    IN p_distribution_id INT, IN p_task_id INT, IN p_shipment_item_id INT,
    IN p_qty DECIMAL(10,2), IN p_is_insert BOOLEAN)
BEGIN
  DECLARE v_task_type     VARCHAR(30);
  DECLARE v_task_status   VARCHAR(30);
  DECLARE v_task_area     INT;
  DECLARE v_task_shipment INT;
  DECLARE v_shipped       DECIMAL(10,2);
  DECLARE v_shipment_id   INT;
  DECLARE v_ship_status   VARCHAR(30);
  DECLARE v_ship_area     INT;
  DECLARE v_done          DECIMAL(10,2);

  SELECT task_type, task_status, disaster_area_id, shipment_id
    INTO v_task_type, v_task_status, v_task_area, v_task_shipment
    FROM DistributionTasks WHERE task_id = p_task_id;

  SELECT si.quantity_shipped, si.shipment_id, s.shipment_status, s.disaster_area_id
    INTO v_shipped, v_shipment_id, v_ship_status, v_ship_area
    FROM ShipmentItems si JOIN Shipments s ON s.shipment_id = si.shipment_id
   WHERE si.shipment_item_id = p_shipment_item_id FOR UPDATE;

  IF v_task_type <> 'Distribution' THEN
    SIGNAL SQLSTATE '45000'
      SET MESSAGE_TEXT = 'BR-21: only a Distribution task can record a distribution.';
  END IF;
  IF p_is_insert AND v_task_status NOT IN ('Planned','InProgress') THEN
    SIGNAL SQLSTATE '45000'
      SET MESSAGE_TEXT = 'The task must be Planned or InProgress to record a distribution.';
  END IF;
  IF v_ship_status <> 'Delivered' THEN
    SIGNAL SQLSTATE '45000'
      SET MESSAGE_TEXT = 'BR-22: goods can be distributed only from a Delivered shipment.';
  END IF;
  IF v_task_area <> v_ship_area
     OR (v_task_shipment IS NOT NULL AND v_task_shipment <> v_shipment_id) THEN
    SIGNAL SQLSTATE '45000'
      SET MESSAGE_TEXT = 'BR-23: the task and the shipment belong to different disaster areas / shipments.';
  END IF;

  SELECT COALESCE(SUM(quantity_distributed), 0) INTO v_done
    FROM DistributionRecords
   WHERE shipment_item_id = p_shipment_item_id
     AND distribution_id <> COALESCE(p_distribution_id, 0);
  IF v_done + p_qty > v_shipped THEN
    SIGNAL SQLSTATE '45000'
      SET MESSAGE_TEXT = 'BR-19: distributed quantity cannot exceed the shipped quantity.';
  END IF;
END$$

-- ---------------------------------------------------------------------
-- Triggers (only where a constraint cannot do the job)
-- ---------------------------------------------------------------------
CREATE TRIGGER trg_alloc_bi BEFORE INSERT ON Allocations FOR EACH ROW
  CALL sp_check_allocation(NULL, NEW.need_id, NEW.allocated_quantity, NEW.status, NULL, NULL)$$

CREATE TRIGGER trg_alloc_bu BEFORE UPDATE ON Allocations FOR EACH ROW
  CALL sp_check_allocation(OLD.allocation_id, NEW.need_id, NEW.allocated_quantity, NEW.status,
                           OLD.allocated_quantity, OLD.status)$$

-- A need's requested quantity cannot drop below its confirmed allocations (BR-08)
CREATE TRIGGER trg_need_bu BEFORE UPDATE ON UrgentNeeds FOR EACH ROW
BEGIN
  DECLARE v_confirmed DECIMAL(10,2);
  IF NEW.requested_quantity < OLD.requested_quantity THEN
    SELECT COALESCE(SUM(allocated_quantity), 0) INTO v_confirmed
      FROM Allocations
     WHERE need_id = NEW.need_id AND status IN ('Approved','Shipped');
    IF NEW.requested_quantity < v_confirmed THEN
      SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'BR-08: requested quantity cannot be lower than the confirmed allocations.';
    END IF;
  END IF;
END$$

CREATE TRIGGER trg_sitem_bi BEFORE INSERT ON ShipmentItems FOR EACH ROW
  CALL sp_check_shipment_item(NEW.shipment_id, NEW.allocation_id, NEW.quantity_shipped)$$

CREATE TRIGGER trg_sitem_bu BEFORE UPDATE ON ShipmentItems FOR EACH ROW
  CALL sp_check_shipment_item(NEW.shipment_id, NEW.allocation_id, NEW.quantity_shipped)$$

CREATE TRIGGER trg_move_bi BEFORE INSERT ON StockMovements FOR EACH ROW
  CALL sp_check_stock_movement(NEW.item_id, NEW.movement_type, NEW.quantity, NEW.shipment_item_id)$$

CREATE TRIGGER trg_dist_bi BEFORE INSERT ON DistributionRecords FOR EACH ROW
  CALL sp_check_distribution(NULL, NEW.task_id, NEW.shipment_item_id, NEW.quantity_distributed, TRUE)$$

CREATE TRIGGER trg_dist_bu BEFORE UPDATE ON DistributionRecords FOR EACH ROW
  CALL sp_check_distribution(OLD.distribution_id, NEW.task_id, NEW.shipment_item_id,
                             NEW.quantity_distributed, FALSE)$$

DELIMITER ;
