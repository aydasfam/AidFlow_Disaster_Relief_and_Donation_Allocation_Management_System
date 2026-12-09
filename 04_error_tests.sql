-- =====================================================================
-- AidFlow  |  04_error_tests.sql
-- Every statement below is EXPECTED TO FAIL. They prove that the
-- constraints and triggers work. Run them ONE AT A TIME (select the
-- statement, then run the selection) and show the error code in the
-- Output panel. From the command line:
--     mysql -u root -p --force aidflow < 04_error_tests.sql
-- Run on fresh seed data (01_schema.sql -> 02_seed.sql). Nothing here
-- changes data, because every statement is rejected.
--
-- Error codes:
--   1062 UNIQUE   1451 / 1452 FOREIGN KEY   3819 CHECK   1048 NOT NULL
--   1644 business rule raised by a trigger (SIGNAL SQLSTATE '45000')
-- =====================================================================
USE aidflow;

-- ---------------------------------------------------------------------
-- Part A. Declarative constraints
-- ---------------------------------------------------------------------

-- E1. Error 1062 (Duplicate entry): second response to the same need (BR-15)
INSERT INTO VolunteerResponses (need_id, volunteer_id, response)
VALUES (1, 1, 'Unavailable');

-- E2. Error 1062: same district twice in the same city (BR-01)
INSERT INTO Districts (city, district_name) VALUES ('İstanbul', 'Avcılar');

-- E3. Error 1062: the same donation line cannot enter stock twice (BR-05, BR-11)
INSERT INTO StockMovements (item_id, movement_type, quantity, donation_item_id)
VALUES (1, 'IN', 500, 1);

-- E4. Error 1451 (Cannot delete parent row): donor with donations (BR-18)
DELETE FROM Donors WHERE donor_id = 1;

-- E5. Error 1451: shipment with shipment lines cannot be deleted (BR-18)
DELETE FROM Shipments WHERE shipment_id = 1;

-- E6. Error 1452 (Cannot add child row): need for a disaster area that does not exist (BR-07)
INSERT INTO UrgentNeeds (disaster_area_id, item_id, requested_quantity, unit)
VALUES (999, 1, 10, 'box');

-- E7. Error 3819 (Check constraint violated): zero quantity (BR-06)
INSERT INTO DonationItems (donation_id, item_id, quantity) VALUES (1, 1, 0);

-- E8. Error 3819: delivered shipment without receipt time and name (BR-12)
UPDATE Shipments SET shipment_status = 'Delivered' WHERE shipment_id = 2;

-- E9. Error 3819: status outside the allowed list
UPDATE Allocations SET status = 'Lost' WHERE allocation_id = 5;

-- E10. Error 1048 (Column cannot be null): volunteer without phone (BR-13)
INSERT INTO Volunteers (district_id, full_name, phone) VALUES (1, 'Test Person', NULL);

-- E11. Error 1062: the same allocation cannot be shipped twice, even in a
--      DIFFERENT shipment (UNIQUE allocation_id, BR-10).
--      Allocation 1 is already on shipment 1; shipment 3 is in the same area.
INSERT INTO ShipmentItems (shipment_id, allocation_id, quantity_shipped)
VALUES (3, 1, 300);

-- E12. Error 1452: a task cannot be linked to a shipment of another
--      disaster area (composite FK, BR-23). Shipment 1 is in area 1.
INSERT INTO DistributionTasks (disaster_area_id, shipment_id, task_type, task_description)
VALUES (2, 1, 'Distribution', 'Wrong area test');

-- ---------------------------------------------------------------------
-- Part B. Quantity and cross-table rules (triggers -> Error 1644)
-- ---------------------------------------------------------------------

-- E13. Allocated quantity > requested quantity (BR-08).
--      Need 1 asks for 300 and already has 300 confirmed (Shipped).
INSERT INTO Allocations (need_id, allocated_quantity, status, approved_by)
VALUES (1, 10, 'Approved', 'Test');

-- E14. Requested quantity cannot be lowered below the confirmed allocations (BR-08).
UPDATE UrgentNeeds SET requested_quantity = 100 WHERE need_id = 1;

-- E15. Approve more than the available stock (BR-09, BR-25).
--      Tent: 30 on hand, all 30 already reserved by allocation 3.
INSERT INTO Allocations (need_id, allocated_quantity, status, approved_by)
VALUES (3, 10, 'Approved', 'Test');

-- E16. A Proposed allocation cannot be shipped (BR-24).
--      Allocation 5 (need 5, area 2) is only Proposed.
INSERT INTO ShipmentItems (shipment_id, allocation_id, quantity_shipped)
VALUES (2, 5, 100);

-- E17. Shipped quantity > allocated quantity.
--      Allocation 3 is 30 tents (fails before the UNIQUE check).
INSERT INTO ShipmentItems (shipment_id, allocation_id, quantity_shipped)
VALUES (3, 3, 31);

-- E18. Allocation and shipment in different disaster areas.
--      Allocation 4 belongs to area 2, shipment 3 to area 1.
INSERT INTO ShipmentItems (shipment_id, allocation_id, quantity_shipped)
VALUES (3, 4, 100);

-- E19. Stock can never become negative (BR-25). Only 250 water boxes on hand.
INSERT INTO StockMovements (item_id, movement_type, quantity, note)
VALUES (1, 'ADJUST_OUT', 1000, 'Negative stock test');

-- E20. An OUT movement must match its shipment line (BR-27).
--      Shipment line 4 is 30 tents, not water.
INSERT INTO StockMovements (item_id, movement_type, quantity, shipment_item_id)
VALUES (1, 'OUT', 30, 4);

-- E21. Only a Distribution task can record a distribution (BR-21).
--      Task 2 is an Unloading task.
INSERT INTO DistributionRecords (task_id, shipment_item_id, quantity_distributed, recorded_by)
VALUES (2, 3, 10, 'Test');

-- E22. Distribution only from a Delivered shipment (BR-22).
--      Task 4 is a Distribution task, but shipment 2 is still Dispatched.
INSERT INTO DistributionRecords (task_id, shipment_item_id, quantity_distributed, recorded_by)
VALUES (4, 3, 10, 'Test');

-- E23. Task and shipment must be in the same disaster area (BR-23).
--      Task 4 is in Üsküdar, shipment line 2 was delivered to Avcılar.
INSERT INTO DistributionRecords (task_id, shipment_item_id, quantity_distributed, recorded_by)
VALUES (4, 2, 10, 'Test');

-- E24. Distributed quantity > shipped quantity (BR-19).
--      Shipment line 2: 250 shipped, 200 already distributed, only 50 left.
INSERT INTO DistributionRecords (task_id, shipment_item_id, quantity_distributed, recorded_by)
VALUES (1, 2, 60, 'Test');
