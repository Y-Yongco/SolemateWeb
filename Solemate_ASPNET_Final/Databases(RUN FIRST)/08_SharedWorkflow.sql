-- Solemate integration migration. Run LAST against the one shared database.
-- Backup first. No tables/data are dropped. Existing procedure signatures are preserved.
USE SolemateDB;
GO
SET XACT_ABORT ON;
GO
IF OBJECT_ID(N'dbo.SolemateRestocks', N'U') IS NULL OR OBJECT_ID(N'dbo.SolemateAlerts', N'U') IS NULL
   OR COL_LENGTH(N'dbo.PurchaseOrders', N'IssuedAt') IS NULL OR COL_LENGTH(N'dbo.Notifications', N'TargetRole') IS NULL
    THROW 51000, 'Install the original schema scripts in the documented order before this migration.', 1;
GO
-- The current WinForms requisition UI and restock schema support one item per request.
-- Avoid guessing how historical multi-line or inconsistent rows should be migrated.
IF EXISTS (SELECT 1 FROM dbo.Requisitions q WHERE q.ApprovalStatus = N'Approved'
    AND q.FulfillmentStatus IN (N'Open', N'PendingRestock', N'PartiallyReleased')
    AND (SELECT COUNT(*) FROM dbo.RequisitionItems l WHERE l.RequisitionId = q.RequisitionId) <> 1)
    THROW 51001, 'An active approved requisition has multiple or missing lines; review historical data before migration.', 1;
GO
-- All app stock mutation procedures take the same transaction-scoped lock.
CREATE OR ALTER PROCEDURE dbo.usp_LockSharedWorkflow
AS
BEGIN
    SET NOCOUNT ON;
    IF @@TRANCOUNT = 0 THROW 51002, 'A workflow transaction is required.', 1;
    DECLARE @LockResult INT;
    EXEC @LockResult = sys.sp_getapplock @Resource = N'Solemate.SharedWorkflow',
        @LockMode = N'Exclusive', @LockOwner = N'Transaction', @LockTimeout = 10000;
    IF @LockResult < 0 THROW 51003, 'Workflow busy; retry the operation.', 1;
END;
GO
-- The same fulfillment policy as the original sufficient-stock approval branch:
-- release the entire outstanding quantity once, or wait. Older request IDs first.
-- QuantityNeeded records the original shortage; QuantityReceived records linked physical receipts only.
CREATE OR ALTER PROCEDURE dbo.usp_ReconcileItemRestocks
    @ItemId INT, @ActorId INT
AS
BEGIN
    SET NOCOUNT ON;
    EXEC dbo.usp_LockSharedWorkflow;
    DECLARE @Stock INT, @Threshold INT;
    SELECT @Stock = CurrentStockQty, @Threshold = RestockThreshold
    FROM dbo.Items WITH (UPDLOCK, HOLDLOCK) WHERE ItemId = @ItemId;
    IF @Stock IS NULL OR @Stock < 0 THROW 51004, 'Invalid item stock.', 1;
    DECLARE @Req INT, @Line INT, @Outstanding INT, @Reference NVARCHAR(40), @Requester INT, @Waiting BIT = 0;
    DECLARE @Allocated BIGINT = 0, @Shortage INT;
    DECLARE pending CURSOR LOCAL STATIC READ_ONLY FOR
        SELECT q.RequisitionId, l.RequisitionItemId, l.QtyRequested - l.QtyReleased, q.RequisitionNumber, q.RequestedById
        FROM dbo.Requisitions q JOIN dbo.RequisitionItems l ON l.RequisitionId = q.RequisitionId
        WHERE l.ItemId = @ItemId AND q.ApprovalStatus = N'Approved'
          AND q.FulfillmentStatus IN (N'Open', N'PendingRestock', N'PartiallyReleased')
          AND l.QtyRequested > l.QtyReleased
        ORDER BY q.RequisitionId, l.RequisitionItemId;
    OPEN pending;
    FETCH NEXT FROM pending INTO @Req, @Line, @Outstanding, @Reference, @Requester;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        IF @Waiting = 0 AND @Stock >= @Outstanding
        BEGIN
            SET @Stock = @Stock - @Outstanding;
            UPDATE dbo.Items SET CurrentStockQty = @Stock WHERE ItemId = @ItemId;
            UPDATE dbo.RequisitionItems SET QtyReleased = QtyRequested, StockAvailableFlag = 1 WHERE RequisitionItemId = @Line;
            UPDATE dbo.Requisitions SET FulfillmentStatus = N'Completed' WHERE RequisitionId = @Req;
            UPDATE dbo.SolemateRestocks SET Status = N'Completed' WHERE RequisitionId = @Req AND ItemId = @ItemId;
            INSERT dbo.InventoryTransactions (TransactionType, ItemId, QtyChange, ReferenceNumber, PerformedById, TriggeredRestockFlag)
            VALUES (N'Releasing', @ItemId, -@Outstanding, @Reference, @ActorId, CASE WHEN @Stock <= @Threshold THEN 1 ELSE 0 END);
            INSERT dbo.SolemateAlerts (EmployeeId, Message)
            VALUES (@Requester, CONCAT(@Reference, N' fulfilled: ', @Outstanding, N' unit(s) released from inventory.'));
            INSERT dbo.SolemateWorkflowLog (ModuleName, PerformedById, Description)
            VALUES (N'Requisition', @ActorId, CONCAT(@Reference, N' automatically fulfilled; released ', @Outstanding, N' unit(s).'));
        END
        ELSE
        BEGIN
            SET @Waiting = 1;
            SET @Shortage = CONVERT(INT, CASE WHEN @Stock <= @Allocated THEN @Outstanding
                WHEN @Stock - @Allocated >= @Outstanding THEN 0 ELSE @Outstanding - (@Stock - @Allocated) END);
            SET @Allocated = @Allocated + @Outstanding;
            UPDATE dbo.RequisitionItems SET StockAvailableFlag = 0 WHERE RequisitionItemId = @Line;
            UPDATE dbo.Requisitions SET FulfillmentStatus = N'PendingRestock' WHERE RequisitionId = @Req;
            IF NOT EXISTS (SELECT 1 FROM dbo.SolemateRestocks WHERE RequisitionId = @Req AND ItemId = @ItemId)
            BEGIN
                INSERT dbo.SolemateRestocks (RequisitionId, ItemId, QuantityNeeded, QuantityReceived, Status)
                VALUES (@Req, @ItemId, @Shortage, 0, N'PendingRestock');
                INSERT dbo.SolemateAlerts (EmployeeId, Message)
                VALUES (@Requester, CONCAT(@Reference, N' approved; awaiting restock. Initial shortage: ', @Shortage, N'.'));
                INSERT dbo.Notifications (Title, Message, Category, ReferenceNumber, ItemId, PerformedById, TargetRole)
                VALUES (N'Requisition needs purchasing', CONCAT(@Reference, N' shortage: ', @Shortage, N' unit(s).'), N'ShortageHold', @Reference, @ItemId, @ActorId, N'Admin');
            END
            ELSE
                UPDATE dbo.SolemateRestocks SET Status = N'PendingRestock' WHERE RequisitionId = @Req AND ItemId = @ItemId;
        END;
        FETCH NEXT FROM pending INTO @Req, @Line, @Outstanding, @Reference, @Requester;
    END;
    CLOSE pending;
    DEALLOCATE pending;
END;
GO
CREATE OR ALTER PROCEDURE dbo.usp_CreateRequisition
    @RequisitionNumber NVARCHAR(40),
    @RequestedById INT,
    @Reason NVARCHAR(255),
    @ItemId INT,
    @SizeColorSpec NVARCHAR(80),
    @QtyRequested INT
AS
BEGIN
    SET NOCOUNT ON;
    BEGIN TRY
        BEGIN TRANSACTION;
        EXEC dbo.usp_LockSharedWorkflow;

        IF @QtyRequested IS NULL OR @QtyRequested <= 0
            THROW 50000, 'Requested quantity must be greater than zero.', 1;

        DECLARE @ActorRole NVARCHAR(20);
        DECLARE @ActorName NVARCHAR(120);
        DECLARE @ItemName NVARCHAR(120);
        DECLARE @RequisitionId INT;
        DECLARE @AvailableStock INT;
        DECLARE @StockFlag BIT = 0;

        SELECT @ActorRole = RoleName, @ActorName = FullName
        FROM dbo.Employees
        WHERE EmployeeId = @RequestedById AND IsActive = 1;

        IF @ActorRole IS NULL OR @ActorRole NOT IN (N'Admin', N'Staff')
            THROW 50010, 'Requester must be an active Admin or Staff employee.', 1;

        SELECT @AvailableStock = CurrentStockQty, @ItemName = ItemName
        FROM dbo.Items
        WHERE ItemId = @ItemId;

        IF @AvailableStock IS NULL
            THROW 50001, 'Selected item does not exist.', 1;

        IF @AvailableStock >= @QtyRequested
            SET @StockFlag = 1;

        INSERT INTO dbo.Requisitions (RequisitionNumber, RequestedById, Reason, Remarks, ApprovalStatus, FulfillmentStatus)
        VALUES (@RequisitionNumber, @RequestedById, @Reason, NULL, N'Pending', N'Open');

        SET @RequisitionId = SCOPE_IDENTITY();

        INSERT INTO dbo.RequisitionItems (RequisitionId, ItemId, SizeColorSpec, QtyRequested, QtyReleased, StockAvailableFlag)
        VALUES (@RequisitionId, @ItemId, @SizeColorSpec, @QtyRequested, 0, @StockFlag);

        INSERT INTO dbo.Notifications (Title, Message, Category, ReferenceNumber, ItemId, PerformedById, TargetRole)
        VALUES (
            N'New Requisition Pending Review',
            CONCAT(@ActorName, N' (', @ActorRole, N') requested ', @QtyRequested, N' ', @ItemName, N' (', @RequisitionNumber, N').'),
            N'RequisitionReview',
            @RequisitionNumber,
            @ItemId,
            @RequestedById,
            N'Admin'
        );

        INSERT INTO dbo.SolemateWorkflowLog (ModuleName, PerformedById, Description)
        VALUES (N'Requisition', @RequestedById, CONCAT(N'Created requisition ', @RequisitionNumber, N' for ', @ItemName, N' x', @QtyRequested));

        INSERT dbo.SolemateAlerts (EmployeeId, Message)
        SELECT EmployeeId, CONCAT(N'New requisition ', @RequisitionNumber, N' submitted by ', @ActorName, N'.')
        FROM dbo.Employees WHERE IsActive = 1 AND RoleName = N'Admin';
        COMMIT TRANSACTION;
        SELECT @RequisitionId AS CreatedRequisitionId;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO
CREATE OR ALTER PROCEDURE dbo.usp_ReviewRequisition
    @RequisitionId INT, @ReviewerId INT, @IsApproved BIT, @Remarks NVARCHAR(255) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRY
        BEGIN TRANSACTION;
        EXEC dbo.usp_LockSharedWorkflow;
        IF NOT EXISTS (SELECT 1 FROM dbo.Employees WHERE EmployeeId = @ReviewerId AND IsActive = 1 AND RoleName = N'Admin')
            THROW 51005, 'Only an active Admin can review requisitions.', 1;
        IF @IsApproved IS NULL THROW 51006, 'Review decision is required.', 1;
        DECLARE @Reference NVARCHAR(40), @Requester INT, @ItemId INT;
        SELECT @Reference = RequisitionNumber, @Requester = RequestedById
        FROM dbo.Requisitions WITH (UPDLOCK, HOLDLOCK) WHERE RequisitionId = @RequisitionId AND ApprovalStatus = N'Pending';
        IF @Reference IS NULL THROW 51007, 'Only pending requisitions can be reviewed.', 1;
        IF (SELECT COUNT(*) FROM dbo.RequisitionItems WHERE RequisitionId = @RequisitionId) <> 1
            THROW 51008, 'A requisition must contain exactly one item in this application.', 1;
        SELECT @ItemId = ItemId FROM dbo.RequisitionItems WHERE RequisitionId = @RequisitionId AND QtyRequested > 0 AND QtyReleased = 0;
        IF @ItemId IS NULL THROW 51009, 'Invalid requisition quantity or prior release.', 1;
        IF @IsApproved = 0
        BEGIN
            IF NULLIF(LTRIM(RTRIM(@Remarks)), N'') IS NULL THROW 51010, 'Revision remarks are required.', 1;
            UPDATE dbo.Requisitions SET ApprovalStatus = N'ReturnedForRevision', FulfillmentStatus = N'Closed', ApprovedById = NULL, Remarks = @Remarks
            WHERE RequisitionId = @RequisitionId;
            INSERT dbo.SolemateAlerts (EmployeeId, Message) VALUES (@Requester, CONCAT(@Reference, N' returned for revision: ', @Remarks));
        END
        ELSE
        BEGIN
            UPDATE dbo.Requisitions SET ApprovalStatus = N'Approved', FulfillmentStatus = N'Open', ApprovedById = @ReviewerId, Remarks = @Remarks
            WHERE RequisitionId = @RequisitionId;
            EXEC dbo.usp_ReconcileItemRestocks @ItemId, @ReviewerId;
        END;
        INSERT dbo.SolemateWorkflowLog (ModuleName, PerformedById, Description)
        VALUES (N'Requisition', @ReviewerId, CONCAT(N'Reviewed ', @Reference, N' (Approved=', @IsApproved, N').'));
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO
CREATE OR ALTER PROCEDURE dbo.usp_ProcessInventoryTransaction
    @TransactionType NVARCHAR(30), @ItemId INT, @Quantity INT, @ReferenceNumber NVARCHAR(60), @PerformedById INT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRY
        BEGIN TRANSACTION;
        EXEC dbo.usp_LockSharedWorkflow;
        DECLARE @Role NVARCHAR(20), @Stock INT, @Threshold INT, @Change INT, @Flag BIT;
        SELECT @Role = RoleName FROM dbo.Employees WHERE EmployeeId = @PerformedById AND IsActive = 1;
        IF @Role IS NULL OR @Role NOT IN (N'Admin', N'Staff') THROW 51011, 'Active Admin or Staff required.', 1;
        IF @Quantity IS NULL OR @Quantity <= 0 OR NULLIF(LTRIM(RTRIM(@ReferenceNumber)), N'') IS NULL
            THROW 51012, 'Positive quantity and reference are required.', 1;
        IF @TransactionType IS NULL OR @TransactionType NOT IN (N'Receiving', N'Releasing') THROW 51013, 'Invalid inventory transaction type.', 1;
        IF EXISTS (SELECT 1 FROM dbo.InventoryTransactions WHERE ReferenceNumber = @ReferenceNumber AND ItemId = @ItemId AND TransactionType = @TransactionType)
            THROW 51014, 'This stock transaction reference was already posted.', 1;
        IF @TransactionType = N'Receiving' AND EXISTS (SELECT 1 FROM dbo.Deliveries WHERE ReceivingNumber = @ReferenceNumber)
            THROW 51015, 'Use Purchasing receiving for a delivery reference; do not post it again in Inventory.', 1;
        SELECT @Stock = CurrentStockQty, @Threshold = RestockThreshold FROM dbo.Items WITH (UPDLOCK, HOLDLOCK) WHERE ItemId = @ItemId;
        IF @Stock IS NULL OR @Stock < 0 THROW 51004, 'Invalid item stock.', 1;
        SET @Change = CASE WHEN @TransactionType = N'Receiving' THEN @Quantity ELSE -@Quantity END;
        IF @Stock + @Change < 0 THROW 51016, 'Insufficient stock.', 1;
        SET @Stock = @Stock + @Change;
        UPDATE dbo.Items SET CurrentStockQty = @Stock WHERE ItemId = @ItemId;
        INSERT dbo.InventoryTransactions (TransactionType, ItemId, QtyChange, ReferenceNumber, PerformedById, TriggeredRestockFlag)
        VALUES (@TransactionType, @ItemId, @Change, @ReferenceNumber, @PerformedById, CASE WHEN @Stock <= @Threshold THEN 1 ELSE 0 END);
        EXEC dbo.usp_ReconcileItemRestocks @ItemId, @PerformedById;
        SELECT @Stock = CurrentStockQty FROM dbo.Items WHERE ItemId = @ItemId;
        SET @Flag = CASE WHEN @Stock <= @Threshold THEN 1 ELSE 0 END;
        COMMIT TRANSACTION;
        SELECT @Stock AS UpdatedStockQty, @Flag AS RestockAlertTriggered, @Role AS PerformedByRole;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO
-- Preserve the legacy mapped entry point, but route it through the same stock authority.
CREATE OR ALTER PROCEDURE dbo.usp_FulfillRequisitionStock @RequisitionId INT, @ActorId INT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRY
        BEGIN TRANSACTION;
        EXEC dbo.usp_LockSharedWorkflow;
        IF NOT EXISTS (SELECT 1 FROM dbo.Employees WHERE EmployeeId = @ActorId AND IsActive = 1 AND RoleName IN (N'Admin', N'Staff'))
            THROW 51011, 'Active Admin or Staff required.', 1;
        DECLARE @ItemId INT;
        SELECT @ItemId = l.ItemId FROM dbo.Requisitions q JOIN dbo.RequisitionItems l ON l.RequisitionId = q.RequisitionId
        WHERE q.RequisitionId = @RequisitionId AND q.ApprovalStatus = N'Approved';
        IF @ItemId IS NULL THROW 51017, 'Approved requisition required.', 1;
        EXEC dbo.usp_ReconcileItemRestocks @ItemId, @ActorId;
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO
-- Physical inspection: one item line per receiving document. Further shipments use a new document.
-- Requisition link comes from the PO, not from a manually selected unrelated request.
CREATE OR ALTER PROCEDURE dbo.usp_ReceiveDeliveryItem
    @DeliveryId INT, @ItemId INT, @QtyExpected INT, @QtyAccepted INT, @QtyRejectedOrShort INT,
    @ConditionStatus NVARCHAR(50), @VarianceNotes NVARCHAR(255), @PerformedById INT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRY
        BEGIN TRANSACTION;
        EXEC dbo.usp_LockSharedWorkflow;
        IF NOT EXISTS (SELECT 1 FROM dbo.Employees WHERE EmployeeId = @PerformedById AND IsActive = 1 AND RoleName IN (N'Admin', N'Staff'))
            THROW 51011, 'Active Admin or Staff required.', 1;
        IF @QtyExpected IS NULL OR @QtyExpected <= 0 OR @QtyAccepted IS NULL OR @QtyAccepted < 0
           OR @QtyRejectedOrShort IS NULL OR @QtyRejectedOrShort < 0 OR CONVERT(BIGINT, @QtyAccepted) + @QtyRejectedOrShort <> @QtyExpected
            THROW 51018, 'Expected quantity must equal accepted plus rejected/short quantity.', 1;
        DECLARE @Reference NVARCHAR(40), @Po INT, @Req INT, @Source NVARCHAR(30), @State NVARCHAR(30), @Remaining INT, @Stock INT, @Threshold INT;
        SELECT @Reference = ReceivingNumber, @Po = PurchaseOrderId, @Req = RequisitionId, @Source = DeliverySourceType, @State = ShipmentStatus
        FROM dbo.Deliveries WITH (UPDLOCK, HOLDLOCK) WHERE DeliveryId = @DeliveryId;
        IF @Reference IS NULL OR @State = N'Completed' THROW 51019, 'Delivery does not exist or is closed.', 1;
        IF EXISTS (SELECT 1 FROM dbo.DeliveryItems WHERE DeliveryId = @DeliveryId AND ItemId = @ItemId)
            THROW 51020, 'This item was already inspected on this delivery. Use a new document for a new shipment.', 1;
        IF @Po IS NULL AND @Source = N'Supplier' THROW 51021, 'Supplier receiving requires an issued purchase order.', 1;
        IF @Po IS NOT NULL
        BEGIN
            SELECT @Req = RequisitionId FROM dbo.PurchaseOrders WITH (UPDLOCK, HOLDLOCK)
            WHERE PurchaseOrderId = @Po AND ApprovalStatus = N'Approved' AND IssuedAt IS NOT NULL AND PoStatus IN (N'Open', N'PartiallyReceived');
            IF @@ROWCOUNT <> 1 THROW 51022, 'Purchase order must be approved, issued and outstanding.', 1;
            SELECT @Remaining = RemainingUndeliveredQty FROM dbo.PurchaseOrderItems WITH (UPDLOCK, HOLDLOCK)
            WHERE PurchaseOrderId = @Po AND ItemId = @ItemId;
            IF @@ROWCOUNT <> 1 OR @Remaining IS NULL OR @QtyExpected > @Remaining
                THROW 51023, 'Item must be on the linked PO and expected quantity cannot exceed its remaining balance.', 1;
            UPDATE dbo.Deliveries SET RequisitionId = @Req, SupplierId = (SELECT SupplierId FROM dbo.PurchaseOrders WHERE PurchaseOrderId = @Po) WHERE DeliveryId = @DeliveryId;
        END;
        IF @Po IS NULL AND @Req IS NOT NULL AND NOT EXISTS (
            SELECT 1 FROM dbo.Requisitions q JOIN dbo.RequisitionItems l ON l.RequisitionId = q.RequisitionId
            WHERE q.RequisitionId = @Req AND q.ApprovalStatus = N'Approved' AND l.ItemId = @ItemId)
            THROW 51029, 'Direct delivery requisition must be approved and match the received item.', 1;
        SELECT @Stock = CurrentStockQty, @Threshold = RestockThreshold FROM dbo.Items WITH (UPDLOCK, HOLDLOCK) WHERE ItemId = @ItemId;
        IF @Stock IS NULL OR @Stock < 0 THROW 51004, 'Invalid item stock.', 1;
        IF EXISTS (SELECT 1 FROM dbo.InventoryTransactions WHERE TransactionType = N'Receiving' AND ItemId = @ItemId AND ReferenceNumber = @Reference)
            THROW 51024, 'This receiving reference is already in the inventory ledger.', 1;
        INSERT dbo.DeliveryItems (DeliveryId, ItemId, QtyExpected, QtyAccepted, QtyRejectedOrShort, ConditionStatus, VarianceNotes)
        VALUES (@DeliveryId, @ItemId, @QtyExpected, @QtyAccepted, @QtyRejectedOrShort, @ConditionStatus, @VarianceNotes);
        IF @QtyAccepted > 0
        BEGIN
            SET @Stock = @Stock + @QtyAccepted;
            UPDATE dbo.Items SET CurrentStockQty = @Stock WHERE ItemId = @ItemId;
            INSERT dbo.InventoryTransactions (TransactionType, ItemId, QtyChange, ReferenceNumber, PerformedById, TriggeredRestockFlag)
            VALUES (N'Receiving', @ItemId, @QtyAccepted, @Reference, @PerformedById, CASE WHEN @Stock <= @Threshold THEN 1 ELSE 0 END);
            -- Linked delivery history is separate from availability and never drives a second stock addition.
            UPDATE dbo.SolemateRestocks SET QuantityReceived = QuantityReceived + @QtyAccepted
            WHERE RequisitionId = @Req AND ItemId = @ItemId;
        END;
        IF @Po IS NOT NULL
        BEGIN
            UPDATE dbo.PurchaseOrderItems SET QtyReceivedCumulative = QtyReceivedCumulative + @QtyAccepted,
                RemainingUndeliveredQty = RemainingUndeliveredQty - @QtyAccepted
            WHERE PurchaseOrderId = @Po AND ItemId = @ItemId;
            UPDATE dbo.PurchaseOrders SET PoStatus = CASE
                WHEN NOT EXISTS (SELECT 1 FROM dbo.PurchaseOrderItems WHERE PurchaseOrderId = @Po AND RemainingUndeliveredQty > 0) THEN N'Completed'
                WHEN EXISTS (SELECT 1 FROM dbo.PurchaseOrderItems WHERE PurchaseOrderId = @Po AND QtyReceivedCumulative > 0) THEN N'PartiallyReceived'
                ELSE N'Open' END WHERE PurchaseOrderId = @Po;
        END;
        UPDATE dbo.Deliveries SET ShipmentStatus = CASE
            WHEN EXISTS (SELECT 1 FROM dbo.DeliveryItems WHERE DeliveryId = @DeliveryId AND QtyRejectedOrShort > 0) THEN N'Discrepancy'
            ELSE N'Pending Admin Review' END WHERE DeliveryId = @DeliveryId;
        IF @QtyRejectedOrShort > 0
            INSERT dbo.Notifications (Title, Message, Category, ReferenceNumber, ItemId, PerformedById, TargetRole)
            VALUES (N'Delivery discrepancy', CONCAT(@Reference, N': ', @QtyRejectedOrShort, N' rejected/short; ', @QtyAccepted, N' accepted.'), N'ShortageHold', @Reference, @ItemId, @PerformedById, N'Admin');
        EXEC dbo.usp_ReconcileItemRestocks @ItemId, @PerformedById;
        INSERT dbo.SolemateWorkflowLog (ModuleName, PerformedById, Description)
        VALUES (N'Purchasing / Delivery', @PerformedById, CONCAT(@Reference, N' inspected; accepted ', @QtyAccepted, N', rejected/short ', @QtyRejectedOrShort, N'.'));
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO
CREATE OR ALTER PROCEDURE dbo.usp_FinalizeDelivery @DeliveryId INT, @FinalShipmentStatus NVARCHAR(30), @AdminId INT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    BEGIN TRY
        BEGIN TRANSACTION;
        EXEC dbo.usp_LockSharedWorkflow;
        IF NOT EXISTS (SELECT 1 FROM dbo.Employees WHERE EmployeeId = @AdminId AND IsActive = 1 AND RoleName = N'Admin')
            THROW 51025, 'Only an active Admin can finalize a delivery.', 1;
        IF @FinalShipmentStatus IS NULL OR @FinalShipmentStatus NOT IN (N'Completed', N'Partial')
            THROW 51026, 'Invalid final delivery status.', 1;
        IF NOT EXISTS (SELECT 1 FROM dbo.DeliveryItems WHERE DeliveryId = @DeliveryId)
            THROW 51027, 'Inspect at least one delivery item before finalizing.', 1;
        UPDATE dbo.Deliveries SET ShipmentStatus = @FinalShipmentStatus, CheckedById = @AdminId
        WHERE DeliveryId = @DeliveryId AND ShipmentStatus <> N'Completed';
        IF @@ROWCOUNT <> 1 THROW 51028, 'Delivery not found or already closed.', 1;
        INSERT dbo.SolemateWorkflowLog (ModuleName, PerformedById, Description)
        VALUES (N'Purchasing / Delivery', @AdminId, CONCAT(N'Delivery #', @DeliveryId, N' finalized: ', @FinalShipmentStatus, N'. No stock reposted.'));
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO
-- Purchasing demand is derived, not copied. Stock and incoming units are allocated only once across
-- outstanding requests for an item, in the same order as the fulfillment procedure.
CREATE OR ALTER VIEW dbo.vw_PurchasingNeeds AS
WITH Incoming AS (
    SELECT l.ItemId, SUM(CONVERT(BIGINT,l.RemainingUndeliveredQty)) AS Qty
    FROM dbo.PurchaseOrderItems l JOIN dbo.PurchaseOrders p ON p.PurchaseOrderId = l.PurchaseOrderId
    WHERE p.ApprovalStatus IN (N'Pending', N'Approved') AND p.PoStatus IN (N'Open', N'PartiallyReceived') GROUP BY l.ItemId
), Demand AS (
    SELECT q.RequisitionId, l.ItemId, q.RequisitionNumber AS Source,
        SUM(CONVERT(BIGINT,l.QtyRequested) - l.QtyReleased) AS Qty
    FROM dbo.Requisitions q JOIN dbo.RequisitionItems l ON l.RequisitionId = q.RequisitionId
    WHERE q.ApprovalStatus = N'Approved' AND q.FulfillmentStatus IN (N'Open', N'PendingRestock', N'PartiallyReleased')
      AND l.QtyRequested > l.QtyReleased
    GROUP BY q.RequisitionId, l.ItemId, q.RequisitionNumber
), DemandQueue AS (
    SELECT d.*, SUM(d.Qty) OVER (PARTITION BY d.ItemId ORDER BY d.RequisitionId ROWS UNBOUNDED PRECEDING) AS Cumulative
    FROM Demand d
), Needs AS (
    SELECT q.RequisitionId, q.Source, i.ItemId, i.ItemName, i.CurrentStockQty, i.RestockThreshold,
        q.Qty AS OutstandingRequest, ISNULL(n.Qty, CONVERT(BIGINT,0)) AS IncomingQty,
        CASE WHEN q.Cumulative <= CONVERT(BIGINT,i.CurrentStockQty) + ISNULL(n.Qty,0) THEN CONVERT(BIGINT,0)
             WHEN q.Cumulative - q.Qty >= CONVERT(BIGINT,i.CurrentStockQty) + ISNULL(n.Qty,0) THEN q.Qty
             ELSE q.Cumulative - CONVERT(BIGINT,i.CurrentStockQty) - ISNULL(n.Qty,0) END AS SuggestedQty,
        i.DefaultUnitCost
    FROM DemandQueue q JOIN dbo.Items i ON i.ItemId = q.ItemId LEFT JOIN Incoming n ON n.ItemId = i.ItemId
), TotalDemand AS (SELECT ItemId, SUM(Qty) AS Qty FROM Demand GROUP BY ItemId)
SELECT RequisitionId, Source, ItemId, ItemName, CurrentStockQty, RestockThreshold, OutstandingRequest, IncomingQty, SuggestedQty, DefaultUnitCost
FROM Needs WHERE SuggestedQty > 0
UNION ALL
SELECT CONVERT(INT,NULL), CONVERT(NVARCHAR(40),N'Restock'), i.ItemId, i.ItemName, i.CurrentStockQty, i.RestockThreshold,
    CONVERT(BIGINT,NULL), ISNULL(n.Qty,CONVERT(BIGINT,0)),
    CONVERT(BIGINT,i.RestockThreshold) + 1 - (CONVERT(BIGINT,i.CurrentStockQty) + ISNULL(n.Qty,0) - ISNULL(d.Qty,0)), i.DefaultUnitCost
FROM dbo.Items i LEFT JOIN Incoming n ON n.ItemId = i.ItemId LEFT JOIN TotalDemand d ON d.ItemId = i.ItemId
-- Do not create a second low-stock demand while an uncovered requisition exists.
WHERE NOT EXISTS (SELECT 1 FROM Needs x WHERE x.ItemId = i.ItemId AND x.SuggestedQty > 0)
AND CONVERT(BIGINT,i.CurrentStockQty) + ISNULL(n.Qty,0) - ISNULL(d.Qty,0) <= i.RestockThreshold;
GO

CREATE OR ALTER PROCEDURE dbo.usp_AddPurchaseOrderItem
    @PurchaseOrderId INT,
    @ItemId INT,
    @QtyOrdered INT,
    @UnitCost DECIMAL(12,2),
    @PerformedById INT
AS
BEGIN
    SET NOCOUNT ON;

    BEGIN TRY
        BEGIN TRANSACTION;
        EXEC dbo.usp_LockSharedWorkflow;

        IF NOT EXISTS (
            SELECT 1
            FROM dbo.Employees
            WHERE EmployeeId = @PerformedById
            AND IsActive = 1
            AND RoleName IN (N'Admin', N'Staff')
        )
            THROW 50100, 'An active Admin or Staff employee is required.', 1;

        IF @QtyOrdered IS NULL OR @QtyOrdered <= 0
           OR @UnitCost IS NULL OR @UnitCost < 0
            THROW 50101, 'Invalid quantity or unit cost.', 1;

        DECLARE @ReqId INT;
        DECLARE @PreparedBy INT;
        DECLARE @Approval NVARCHAR(30);
        DECLARE @Status NVARCHAR(30);
        DECLARE @Stock INT;
        DECLARE @Threshold INT;
        DECLARE @Outstanding BIGINT;
        DECLARE @Incoming BIGINT;

        SELECT
            @ReqId = RequisitionId,
            @PreparedBy = PreparedById,
            @Approval = ApprovalStatus,
            @Status = PoStatus
        FROM dbo.PurchaseOrders WITH (UPDLOCK, HOLDLOCK)
        WHERE PurchaseOrderId = @PurchaseOrderId;

        IF @PreparedBy IS NULL
           OR @Approval <> N'Pending'
           OR @Status <> N'Open'
            THROW 50102, 'Only an open pending PO can be edited.', 1;

        IF @PreparedBy <> @PerformedById
        AND NOT EXISTS (
            SELECT 1
            FROM dbo.Employees
            WHERE EmployeeId = @PerformedById
            AND RoleName = N'Admin'
            AND IsActive = 1
        )
            THROW 50103, 'Only the preparer or an Admin can add lines.', 1;

        SELECT
            @Stock = CurrentStockQty,
            @Threshold = RestockThreshold
        FROM dbo.Items WITH (UPDLOCK, HOLDLOCK)
        WHERE ItemId = @ItemId;

        IF @Stock IS NULL
            THROW 50104, 'Item not found.', 1;

        IF EXISTS (
            SELECT 1
            FROM dbo.PurchaseOrderItems
            WHERE PurchaseOrderId = @PurchaseOrderId
            AND ItemId = @ItemId
        )
            THROW 50105, 'Item already exists on this PO.', 1;

        -- Use exactly the same uncovered demand as the requirements screen.
        IF NOT EXISTS (SELECT 1 FROM dbo.vw_PurchasingNeeds WHERE ItemId = @ItemId
            AND (RequisitionId = @ReqId OR (RequisitionId IS NULL AND @ReqId IS NULL))
            AND SuggestedQty >= @QtyOrdered)
            THROW 50107, 'Quantity exceeds the current uncovered purchasing requirement. Refresh requirements.', 1;

        INSERT INTO dbo.PurchaseOrderItems (
            PurchaseOrderId,
            ItemId,
            QtyOrdered,
            UnitCost,
            QtyReceivedCumulative,
            RemainingUndeliveredQty
        )
        VALUES (
            @PurchaseOrderId,
            @ItemId,
            @QtyOrdered,
            @UnitCost,
            0,
            @QtyOrdered
        );

        UPDATE dbo.PurchaseOrders
        SET BudgetValidated = 0
        WHERE PurchaseOrderId = @PurchaseOrderId;

        COMMIT TRANSACTION;

    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;

        THROW;
    END CATCH;
END;
GO

CREATE OR ALTER PROCEDURE dbo.usp_CreatePurchaseOrder
    @PoNumber NVARCHAR(40),
    @OrderDate DATE,
    @SupplierId INT,
    @PreparedById INT,
    @ItemId INT,
    @QtyOrdered INT,
    @UnitCost DECIMAL(12,2),
    @RequisitionId INT = NULL,
    @ReturnCreatedId BIT = 1
AS
BEGIN
    SET NOCOUNT ON;

    BEGIN TRY
        BEGIN TRANSACTION;
        EXEC dbo.usp_LockSharedWorkflow;

        IF NOT EXISTS (
            SELECT 1
            FROM dbo.Employees
            WHERE EmployeeId = @PreparedById
            AND IsActive = 1
            AND RoleName IN (N'Admin', N'Staff')
        )
            THROW 50100, 'An active Admin or Staff employee is required.', 1;

        IF NULLIF(LTRIM(RTRIM(@PoNumber)), N'') IS NULL
           OR @OrderDate IS NULL
            THROW 50109, 'PO number and order date are required.', 1;

        IF NOT EXISTS (
            SELECT 1
            FROM dbo.Suppliers
            WHERE SupplierId = @SupplierId
        )
            THROW 50110, 'Supplier not found.', 1;

        IF @RequisitionId IS NOT NULL
        AND NOT EXISTS (
            SELECT 1
            FROM dbo.Requisitions
            WHERE RequisitionId = @RequisitionId
            AND ApprovalStatus = N'Approved'
            AND FulfillmentStatus IN (
                N'Open',
                N'PendingRestock',
                N'PartiallyReleased'
            )
        )
            THROW 50106, 'Requisition must be approved and unfulfilled.', 1;

        INSERT INTO dbo.PurchaseOrders (
            PoNumber,
            OrderDate,
            SupplierId,
            PreparedById,
            RequisitionId,
            BudgetValidated,
            ApprovalStatus,
            PoStatus
        )
        VALUES (
            @PoNumber,
            @OrderDate,
            @SupplierId,
            @PreparedById,
            @RequisitionId,
            0,
            N'Pending',
            N'Open'
        );

        DECLARE @PurchaseOrderId INT;

        SET @PurchaseOrderId = CONVERT(INT, SCOPE_IDENTITY());

        EXEC dbo.usp_AddPurchaseOrderItem
            @PurchaseOrderId,
            @ItemId,
            @QtyOrdered,
            @UnitCost,
            @PreparedById;

        COMMIT TRANSACTION;

        IF @ReturnCreatedId = 1
            SELECT @PurchaseOrderId AS CreatedPurchaseOrderId;

    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;

        THROW;
    END CATCH;
END;
GO

CREATE OR ALTER PROCEDURE dbo.usp_RecordPurchaseEstimate
    @SupplierId INT,
    @ItemId INT,
    @RequisitionId INT = NULL,
    @Qty INT,
    @UnitCost DECIMAL(12,2),
    @VendorReference NVARCHAR(80),
    @ActorId INT
AS
BEGIN
    SET NOCOUNT ON;

    BEGIN TRY
        BEGIN TRANSACTION;
        EXEC dbo.usp_LockSharedWorkflow;

        IF NOT EXISTS
        (
            SELECT 1
            FROM dbo.Employees
            WHERE EmployeeId = @ActorId
            AND IsActive = 1
            AND RoleName IN (N'Admin', N'Staff')
        )
            THROW 50200, 'Active employee required.', 1;

        IF @Qty IS NULL OR @Qty <= 0
           OR @UnitCost IS NULL OR @UnitCost < 0
           OR NULLIF(LTRIM(RTRIM(@VendorReference)), '') IS NULL
            THROW 50201, 'Invalid estimate information.', 1;

        IF NOT EXISTS
        (
            SELECT 1
            FROM dbo.vw_PurchasingNeeds

            WHERE ItemId = @ItemId AND SuggestedQty >= @Qty

            AND
            (
                RequisitionId = @RequisitionId

                OR
                (
                    RequisitionId IS NULL
                    AND @RequisitionId IS NULL
                )
            )
        )
            THROW 50202, 'No current purchasing requirement.', 1;

        INSERT INTO dbo.PurchaseEstimates
        (
            SupplierId,
            ItemId,
            RequisitionId,
            Qty,
            UnitCost,
            VendorReference,
            RecordedById
        )
        VALUES
        (
            @SupplierId,
            @ItemId,
            @RequisitionId,
            @Qty,
            @UnitCost,
            @VendorReference,
            @ActorId
        );

        COMMIT TRANSACTION;

    END TRY

    BEGIN CATCH

        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;

        THROW;

    END CATCH;
END;
GO

CREATE OR ALTER PROCEDURE dbo.usp_CreateDraftFromEstimate
    @EstimateId INT,
    @PoNumber NVARCHAR(40),
    @ActorId INT
AS
BEGIN
    SET NOCOUNT ON;

    BEGIN TRY
        BEGIN TRANSACTION;
        EXEC dbo.usp_LockSharedWorkflow;

        DECLARE @Supplier INT;
        DECLARE @Item INT;
        DECLARE @Req INT;
        DECLARE @Qty INT;
        DECLARE @Cost DECIMAL(12,2);
        DECLARE @Date DATE = CAST(GETDATE() AS DATE);
        DECLARE @PO INT;

        SELECT
            @Supplier = SupplierId,
            @Item = ItemId,
            @Req = RequisitionId,
            @Qty = Qty,
            @Cost = UnitCost

        FROM dbo.PurchaseEstimates
            WITH (UPDLOCK, HOLDLOCK)

        WHERE EstimateId = @EstimateId
        AND PurchaseOrderId IS NULL;

        IF @Supplier IS NULL
            THROW 50203, 'Estimate not found or already used.', 1;

        EXEC dbo.usp_CreatePurchaseOrder
            @PoNumber,
            @Date,
            @Supplier,
            @ActorId,
            @Item,
            @Qty,
            @Cost,
            @Req,
            0;

        SELECT @PO = PurchaseOrderId
        FROM dbo.PurchaseOrders
        WHERE PoNumber = @PoNumber;

        UPDATE dbo.PurchaseEstimates

        SET PurchaseOrderId = @PO

        WHERE EstimateId = @EstimateId;

        COMMIT TRANSACTION;

    END TRY

    BEGIN CATCH

        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;

        THROW;

    END CATCH;
END;
GO

CREATE OR ALTER PROCEDURE dbo.usp_ValidatePurchaseBudget
    @PurchaseOrderId INT,
    @ReviewerId INT,
    @BudgetValidated BIT
AS
BEGIN
    SET NOCOUNT ON;

    BEGIN TRY
        BEGIN TRANSACTION;
        EXEC dbo.usp_LockSharedWorkflow;

        IF NOT EXISTS (
            SELECT 1
            FROM dbo.Employees
            WHERE EmployeeId = @ReviewerId
            AND IsActive = 1
            AND RoleName = N'Admin'
        )
            THROW 50111, 'Only an active Admin may review purchasing.', 1;

        IF @BudgetValidated IS NULL
            THROW 50112, 'Budget decision is required.', 1;

        UPDATE dbo.PurchaseOrders
        SET BudgetValidated = @BudgetValidated
        WHERE PurchaseOrderId = @PurchaseOrderId
        AND ApprovalStatus = N'Pending'
        AND PoStatus = N'Open';

        IF @@ROWCOUNT <> 1
            THROW 50102, 'Only an open pending PO can be edited.', 1;

        COMMIT TRANSACTION;

    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;

        THROW;
    END CATCH;
END;
GO

CREATE OR ALTER PROCEDURE dbo.usp_ReviewPurchaseOrder
    @PurchaseOrderId INT,
    @ReviewerId INT,
    @IsApproved BIT
AS
BEGIN
    SET NOCOUNT ON;

    BEGIN TRY
        BEGIN TRANSACTION;
        EXEC dbo.usp_LockSharedWorkflow;

        IF NOT EXISTS (
            SELECT 1
            FROM dbo.Employees
            WHERE EmployeeId = @ReviewerId
            AND IsActive = 1
            AND RoleName = N'Admin'
        )
            THROW 50111, 'Only an active Admin may review purchasing.', 1;

        IF @IsApproved IS NULL
            THROW 50113, 'Approval decision is required.', 1;

        DECLARE @Budget BIT;
        DECLARE @ReqId INT;

        SELECT
            @Budget = BudgetValidated,
            @ReqId = RequisitionId
        FROM dbo.PurchaseOrders WITH (UPDLOCK, HOLDLOCK)
        WHERE PurchaseOrderId = @PurchaseOrderId
        AND ApprovalStatus = N'Pending'
        AND PoStatus = N'Open';

        IF @Budget IS NULL
            THROW 50102, 'Only an open pending PO can be reviewed.', 1;

        IF @IsApproved = 1
        BEGIN
            IF @Budget = 0
                THROW 50114, 'Validate the budget before approval.', 1;

            IF NOT EXISTS (
                SELECT 1
                FROM dbo.PurchaseOrderItems
                WHERE PurchaseOrderId = @PurchaseOrderId
            )
                THROW 50115, 'PO must contain at least one item.', 1;

            IF @ReqId IS NOT NULL
            AND NOT EXISTS (
                SELECT 1
                FROM dbo.Requisitions
                WHERE RequisitionId = @ReqId
                AND ApprovalStatus = N'Approved'
                AND FulfillmentStatus IN (
                    N'Open',
                    N'PendingRestock',
                    N'PartiallyReleased'
                )
            )
                THROW 50106, 'Requisition must be approved and unfulfilled.', 1;
        END;

        UPDATE dbo.PurchaseOrders
        SET ApprovedById = @ReviewerId,
            ApprovalStatus = CASE
                WHEN @IsApproved = 1 THEN N'Approved'
                ELSE N'Rejected'
            END,
            PoStatus = CASE
                WHEN @IsApproved = 1 THEN N'Open'
                ELSE N'Cancelled'
            END
        WHERE PurchaseOrderId = @PurchaseOrderId;

        COMMIT TRANSACTION;

    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;

        THROW;
    END CATCH;
END;
GO

CREATE OR ALTER PROCEDURE dbo.usp_CancelPurchaseOrder
    @PurchaseOrderId INT,
    @ReviewerId INT
AS
BEGIN
    SET NOCOUNT ON;

    BEGIN TRY
        BEGIN TRANSACTION;
        EXEC dbo.usp_LockSharedWorkflow;

        IF NOT EXISTS (
            SELECT 1
            FROM dbo.Employees
            WHERE EmployeeId = @ReviewerId
            AND IsActive = 1
            AND RoleName = N'Admin'
        )
            THROW 50111, 'Only an active Admin may review purchasing.', 1;

        IF NOT EXISTS (
            SELECT 1
            FROM dbo.PurchaseOrders WITH (UPDLOCK, HOLDLOCK)
            WHERE PurchaseOrderId = @PurchaseOrderId
            AND PoStatus = N'Open'
        )
            THROW 50116, 'Only an open PO may be cancelled.', 1;

        IF EXISTS (
            SELECT 1
            FROM dbo.PurchaseOrderItems
            WHERE PurchaseOrderId = @PurchaseOrderId
            AND QtyReceivedCumulative > 0
        )
            THROW 50117, 'Cannot cancel a PO with accepted receipts.', 1;

        UPDATE dbo.PurchaseOrders
        SET PoStatus = N'Cancelled'
        WHERE PurchaseOrderId = @PurchaseOrderId;

        COMMIT TRANSACTION;

    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;

        THROW;
    END CATCH;
END;
GO

CREATE OR ALTER PROCEDURE dbo.usp_ReviewPurchasingDraft
    @PurchaseOrderId INT,
    @ActorId INT,
    @Approve BIT,
    @AvailableBudget DECIMAL(18,2),
    @ApprovalLimit DECIMAL(18,2),
    @Notes NVARCHAR(255)
AS
BEGIN
    SET NOCOUNT ON;

    BEGIN TRY
        BEGIN TRANSACTION;
        EXEC dbo.usp_LockSharedWorkflow;

        IF NOT EXISTS
        (
            SELECT 1
            FROM dbo.Employees

            WHERE EmployeeId = @ActorId
            AND IsActive = 1
            AND RoleName = N'Admin'
        )
            THROW 50204, 'Only an active Admin can review purchases.', 1;

        IF @Approve IS NULL
            THROW 50205, 'Approval decision required.', 1;

        IF NOT EXISTS
        (
            SELECT 1
            FROM dbo.PurchaseOrders
                WITH (UPDLOCK, HOLDLOCK)

            WHERE PurchaseOrderId = @PurchaseOrderId
            AND ApprovalStatus = N'Pending'
            AND PoStatus = N'Open'
        )
            THROW 50206, 'Select an open pending purchase draft.', 1;

        DECLARE @Total DECIMAL(38,2);

        SELECT @Total = SUM(QtyOrdered * UnitCost)
        FROM dbo.PurchaseOrderItems
        WHERE PurchaseOrderId = @PurchaseOrderId;

        IF @Approve = 1
        AND
        (
            @Total IS NULL
            OR @AvailableBudget IS NULL
            OR @ApprovalLimit IS NULL
            OR @AvailableBudget < @Total
            OR @ApprovalLimit < @Total
        )
            THROW 50207, 'Purchase exceeds budget or approval limit.', 1;

        IF @Approve = 0
        AND NULLIF(LTRIM(RTRIM(@Notes)), '') IS NULL
            THROW 50208, 'Rejection feedback is required.', 1;

        UPDATE dbo.PurchaseOrders

        SET AvailableBudget = @AvailableBudget,
            ApprovalLimit = @ApprovalLimit,
            ReviewNotes = @Notes

        WHERE PurchaseOrderId = @PurchaseOrderId;

        EXEC dbo.usp_ValidatePurchaseBudget
            @PurchaseOrderId,
            @ActorId,
            @Approve;

        EXEC dbo.usp_ReviewPurchaseOrder
            @PurchaseOrderId,
            @ActorId,
            @Approve;

        COMMIT TRANSACTION;

    END TRY

    BEGIN CATCH

        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;

        THROW;

    END CATCH;
END;
GO

CREATE OR ALTER PROCEDURE dbo.usp_MarkPurchaseOrderIssued
    @PurchaseOrderId INT,
    @ActorId INT
AS
BEGIN
    SET NOCOUNT ON;

    BEGIN TRY
        BEGIN TRANSACTION;
        EXEC dbo.usp_LockSharedWorkflow;

        IF NOT EXISTS
        (
            SELECT 1
            FROM dbo.Employees

            WHERE EmployeeId = @ActorId
            AND IsActive = 1
            AND RoleName IN (N'Admin', N'Staff')
        )
            THROW 50200, 'Active employee required.', 1;

        UPDATE dbo.PurchaseOrders

        SET IssuedAt = GETDATE()

        WHERE PurchaseOrderId = @PurchaseOrderId
        AND ApprovalStatus = N'Approved'
        AND BudgetValidated = 1
        AND PoStatus = N'Open'
        AND IssuedAt IS NULL;

        IF @@ROWCOUNT <> 1
            THROW 50209, 'Only an approved unissued PO may be issued.', 1;

        COMMIT TRANSACTION;

    END TRY

    BEGIN CATCH

        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;

        THROW;

    END CATCH;
END;
GO
-- Repair legacy pending restock receipt counters using already recorded, linked accepted lines.
-- Never add those quantities to Items again. Existing completed/closed history is not reopened.
BEGIN TRY
    BEGIN TRANSACTION;
    EXEC dbo.usp_LockSharedWorkflow;
    UPDATE r SET QuantityReceived = ISNULL(x.Accepted,0)
    FROM dbo.SolemateRestocks r
    OUTER APPLY (
        SELECT SUM(CONVERT(BIGINT,l.QtyAccepted)) AS Accepted
        FROM dbo.DeliveryItems l JOIN dbo.Deliveries d ON d.DeliveryId = l.DeliveryId
        LEFT JOIN dbo.PurchaseOrders p ON p.PurchaseOrderId = d.PurchaseOrderId
        WHERE l.ItemId = r.ItemId AND (CASE WHEN d.PurchaseOrderId IS NOT NULL THEN p.RequisitionId ELSE d.RequisitionId END) = r.RequisitionId
    ) x
    WHERE EXISTS (SELECT 1 FROM dbo.Requisitions q WHERE q.RequisitionId = r.RequisitionId
        AND q.ApprovalStatus = N'Approved' AND q.FulfillmentStatus IN (N'Open', N'PendingRestock', N'PartiallyReleased'));
    DECLARE @Item INT, @Actor INT;
    SELECT @Actor = MIN(EmployeeId) FROM dbo.Employees WHERE IsActive = 1 AND RoleName = N'Admin';
    IF @Actor IS NOT NULL
    BEGIN
        DECLARE items CURSOR LOCAL FAST_FORWARD FOR
            SELECT DISTINCT l.ItemId FROM dbo.RequisitionItems l JOIN dbo.Requisitions q ON q.RequisitionId = l.RequisitionId
            WHERE q.ApprovalStatus = N'Approved' AND q.FulfillmentStatus IN (N'Open',N'PendingRestock',N'PartiallyReleased') AND l.QtyRequested > l.QtyReleased;
        OPEN items;
        FETCH NEXT FROM items INTO @Item;
        WHILE @@FETCH_STATUS = 0
        BEGIN
            EXEC dbo.usp_ReconcileItemRestocks @Item, @Actor;
            FETCH NEXT FROM items INTO @Item;
        END;
        CLOSE items;
        DEALLOCATE items;
    END;
    COMMIT TRANSACTION;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
    THROW;
END CATCH;
GO
PRINT 'Shared Solemate workflow migration installed.';
GO
