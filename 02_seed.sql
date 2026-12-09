-- =====================================================================
-- AidFlow  |  02_seed.sql
-- Sample data. Run AFTER 01_schema.sql (on freshly created, empty tables).
-- All people and organisations are fictional.
--
-- The rows are inserted in the real business order (stock IN -> allocation
-- -> shipment -> stock OUT -> distribution), because the triggers created
-- by 01_schema.sql check every quantity rule while the data is loaded.
-- Allocations and ShipmentItems have no item_id: the item comes from the need.
-- =====================================================================
USE aidflow;

INSERT INTO Districts (district_id, city, district_name) VALUES
  (1, 'İstanbul', 'Avcılar'),
  (2, 'İstanbul', 'Üsküdar'),
  (3, 'İstanbul', 'Kadıköy'),
  (4, 'İstanbul', 'Fatih'),
  (5, 'İstanbul', 'Beşiktaş');

INSERT INTO InventoryItems (item_id, item_name, category, default_unit) VALUES
  (1, 'Bottled Water 1.5L', 'Water',   'box'),
  (2, 'Blanket',            'Shelter', 'piece'),
  (3, 'Hygiene Kit',        'Hygiene', 'kit'),
  (4, 'Canned Food',        'Food',    'box'),
  (5, 'Tent',               'Shelter', 'piece'),
  (6, 'Baby Diapers',       'Hygiene', 'pack');

INSERT INTO Donors (donor_id, donor_type, full_name, phone, email) VALUES
  (1, 'Organization', 'Marmara Gıda A.Ş.',   '0212 555 01 01', 'bagis@marmaragida.example'),
  (2, 'Individual',   'Ayşe Demir',          '0532 555 02 02', 'ayse.demir@mail.example'),
  (3, 'Organization', 'Yardım Eli Derneği',  '0216 555 03 03', 'iletisim@yardimeli.example'),
  (4, 'Individual',   'Mehmet Kaya',         '0541 555 04 04', NULL);

INSERT INTO Donations (donation_id, donor_id, received_at, received_by, status) VALUES
  (1, 1, '2026-11-02 10:15:00', 'Selin Aksoy', 'Received'),
  (2, 2, '2026-11-03 14:40:00', 'Selin Aksoy', 'Received'),
  (3, 3, '2026-11-04 09:05:00', 'Burak Şahin', 'Received'),
  (4, 4, '2026-11-05 16:20:00', 'Burak Şahin', 'Received');

INSERT INTO DonationItems (donation_item_id, donation_id, item_id, quantity, item_condition) VALUES
  (1, 1, 1, 500, 'New'),
  (2, 1, 4, 300, 'New'),
  (3, 2, 2,  40, 'Good'),
  (4, 3, 2, 400, 'New'),
  (5, 3, 3, 250, 'New'),
  (6, 3, 5,  30, 'New'),
  (7, 4, 6,  60, 'New'),
  (8, 4, 4,  20, 'Expired');   -- rejected: no stock movement is created (BR-04)

-- Incoming stock: one IN movement per accepted donation line
INSERT INTO StockMovements (item_id, movement_type, quantity, donation_item_id, recorded_at) VALUES
  (1, 'IN', 500, 1, '2026-11-02 10:30:00'),
  (4, 'IN', 300, 2, '2026-11-02 10:30:00'),
  (2, 'IN',  40, 3, '2026-11-03 14:50:00'),
  (2, 'IN', 400, 4, '2026-11-04 09:20:00'),
  (3, 'IN', 250, 5, '2026-11-04 09:20:00'),
  (5, 'IN',  30, 6, '2026-11-04 09:20:00'),
  (6, 'IN',  60, 7, '2026-11-05 16:30:00');

INSERT INTO DisasterAreas (disaster_area_id, district_id, incident_name, incident_type, status, created_at) VALUES
  (1, 1, 'Avcılar Earthquake Response', 'Earthquake', 'Active', '2026-11-05 08:00:00'),
  (2, 2, 'Üsküdar Coastal Flood',       'Flood',      'Active', '2026-11-06 07:30:00');

-- Need status follows the DISTRIBUTED quantity (see DistributionRecords below):
--   need 1: 300 of 300 distributed -> Fulfilled
--   need 2: 200 of 400 distributed -> PartiallyFulfilled
--   need 3, 4, 5: nothing distributed yet -> Open
--   (need 4 is already shipped, but a shipment does not fulfil a need)
INSERT INTO UrgentNeeds (need_id, disaster_area_id, item_id, requested_quantity, unit, priority, status, created_at) VALUES
  (1, 1, 2, 300, 'piece', 'Critical', 'Fulfilled',          '2026-11-05 08:30:00'),
  (2, 1, 1, 400, 'box',   'High',     'PartiallyFulfilled', '2026-11-05 08:35:00'),
  (3, 1, 5,  50, 'piece', 'Critical', 'Open',               '2026-11-05 08:40:00'),
  (4, 2, 3, 100, 'kit',   'Medium',   'Open',               '2026-11-06 08:00:00'),
  (5, 2, 1, 150, 'box',   'High',     'Open',               '2026-11-06 08:05:00');

-- Allocation 5 is only Proposed: it is not counted as allocated and reserves no stock (BR-24)
INSERT INTO Allocations (allocation_id, need_id, allocated_quantity, status, allocated_at, approved_by) VALUES
  (1, 1, 300, 'Shipped',  '2026-11-05 09:00:00', 'Deniz Arslan'),
  (2, 2, 250, 'Shipped',  '2026-11-05 09:05:00', 'Deniz Arslan'),
  (3, 3,  30, 'Approved', '2026-11-05 09:10:00', 'Deniz Arslan'),
  (4, 4, 100, 'Shipped',  '2026-11-06 08:30:00', 'Deniz Arslan'),
  (5, 5, 100, 'Proposed', '2026-11-06 08:35:00', NULL);

INSERT INTO Shipments (shipment_id, disaster_area_id, shipment_status, created_at, dispatched_at, received_at, received_by) VALUES
  (1, 1, 'Delivered',  '2026-11-05 09:30:00', '2026-11-05 11:00:00', '2026-11-05 13:30:00', 'Emre Yıldız'),
  (2, 2, 'Dispatched', '2026-11-06 09:00:00', '2026-11-06 10:15:00', NULL, NULL),
  (3, 1, 'Preparing',  '2026-11-06 12:00:00', NULL, NULL, NULL);

-- Each allocation appears on at most one shipment line (UNIQUE allocation_id, BR-10)
INSERT INTO ShipmentItems (shipment_item_id, shipment_id, allocation_id, quantity_shipped) VALUES
  (1, 1, 1, 300),
  (2, 1, 2, 250),
  (3, 2, 4, 100),
  (4, 3, 3,  30);

-- Outgoing stock: one OUT movement per dispatched shipment line (BR-11).
-- Shipment 3 is still Preparing, so its line has no OUT movement yet.
INSERT INTO StockMovements (item_id, movement_type, quantity, shipment_item_id, recorded_at) VALUES
  (2, 'OUT', 300, 1, '2026-11-05 11:00:00'),
  (1, 'OUT', 250, 2, '2026-11-05 11:00:00'),
  (3, 'OUT', 100, 3, '2026-11-06 10:15:00');

-- Correction is a new row, old rows are never edited (BR-05)
INSERT INTO StockMovements (item_id, movement_type, quantity, recorded_at, note) VALUES
  (4, 'ADJUST_OUT', 5, '2026-11-07 17:00:00', 'Damaged boxes found during stock count');

INSERT INTO Volunteers (volunteer_id, district_id, full_name, phone, email, skills, registration_status) VALUES
  (1, 1, 'Elif Yılmaz',   '0533 555 11 11', 'elif.yilmaz@mail.example',  'First aid',          'Active'),
  (2, 1, 'Can Öztürk',    '0534 555 12 12', 'can.ozturk@mail.example',   'Driving (B class)',  'Active'),
  (3, 2, 'Zehra Çelik',   '0535 555 13 13', 'zehra.celik@mail.example',  'Logistics',          'Active'),
  (4, 2, 'Onur Aydın',    '0536 555 14 14', NULL,                        'Heavy lifting',      'Active'),
  (5, 3, 'Merve Koç',     '0537 555 15 15', 'merve.koc@mail.example',    'Translation (EN/AR)','Inactive');

-- Notifications are simulated: these rows are records, no real SMS/e-mail was sent
INSERT INTO VolunteerNotifications (need_id, volunteer_id, channel, delivery_status, sent_at) VALUES
  (1, 1, 'SMS',   'Sent',   '2026-11-05 08:45:00'),
  (1, 1, 'EMAIL', 'Sent',   '2026-11-05 08:45:00'),
  (1, 2, 'SMS',   'Sent',   '2026-11-05 08:45:00'),
  (4, 3, 'SMS',   'Sent',   '2026-11-06 08:10:00'),
  (4, 4, 'SMS',   'Failed', '2026-11-06 08:10:00');

INSERT INTO VolunteerResponses (need_id, volunteer_id, response, responded_at) VALUES
  (1, 1, 'Available',   '2026-11-05 08:52:00'),
  (1, 2, 'Unavailable', '2026-11-05 09:10:00'),
  (4, 3, 'Available',   '2026-11-06 08:25:00');

-- A task linked to a shipment must be in the same disaster area (BR-23).
-- Task 4 waits for shipment 2 to be delivered before goods can be handed out.
INSERT INTO DistributionTasks (task_id, disaster_area_id, shipment_id, task_type, task_description, task_status, created_at) VALUES
  (1, 1, 1,    'Distribution', 'Distribute blankets and water at the Avcılar assembly point', 'InProgress', '2026-11-05 13:45:00'),
  (2, 2, 2,    'Unloading',    'Unload hygiene kits at the Üsküdar pier depot',               'Planned',    '2026-11-06 10:30:00'),
  (3, 1, NULL, 'Sorting',      'Sort incoming goods by category at the Avcılar tent area',    'Planned',    '2026-11-06 12:30:00'),
  (4, 2, 2,    'Distribution', 'Distribute hygiene kits to families at Üsküdar after receipt','Planned',    '2026-11-06 12:45:00');

INSERT INTO VolunteerAssignments (task_id, volunteer_id, assignment_status, assigned_at) VALUES
  (1, 1, 'Accepted', '2026-11-05 13:50:00'),
  (1, 2, 'Declined', '2026-11-05 13:50:00'),
  (2, 3, 'Assigned', '2026-11-06 10:35:00'),
  (2, 4, 'Assigned', '2026-11-06 10:35:00'),
  (4, 3, 'Assigned', '2026-11-06 12:50:00');

-- Only a Distribution task, only from a Delivered shipment of the same area,
-- and never more than was shipped (BR-19, BR-21, BR-22, BR-23)
INSERT INTO DistributionRecords (task_id, shipment_item_id, quantity_distributed, distributed_at, recorded_by) VALUES
  (1, 1, 180, '2026-11-05 15:00:00', 'Elif Yılmaz'),
  (1, 1, 120, '2026-11-05 18:00:00', 'Elif Yılmaz'),
  (1, 2, 200, '2026-11-05 18:10:00', 'Elif Yılmaz');
