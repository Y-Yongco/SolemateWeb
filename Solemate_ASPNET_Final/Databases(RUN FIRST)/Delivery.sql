USE SolemateDB;
GO

-- =============================================
-- SINGLE-BRANCH DELIVERIES ADJUSTMENTS
-- =============================================

-- 1. Enforce valid single-branch DeliverySourceType values
IF NOT EXISTS (
    SELECT 1
    FROM sys.check_constraints
    WHERE name = N'CHK_Deliveries_DeliverySourceType_SingleBranch'
      AND parent_object_id = OBJECT_ID(N'dbo.Deliveries')
)
BEGIN
    ALTER TABLE dbo.Deliveries
    ADD CONSTRAINT CHK_Deliveries_DeliverySourceType_SingleBranch
        CHECK (DeliverySourceType IN (N'Supplier', N'Branch', N'Internal'));
END;
GO

-- 2. Receive Delivery Line Item & Sync PO / Branch Inventory Ledger (Admin or Staff)
CREATE OR ALTER PROCEDURE dbo.usp_ReceiveDeliveryItem
    @DeliveryId INT,
    @ItemId INT,
    @QtyExpected INT,
    @QtyAccepted INT,
    @QtyRejectedOrShort INT,
    @ConditionStatus NVARCHAR(50),
    @VarianceNotes NVARCHAR(255),
    @PerformedById INT
AS
BEGIN
    SET NOCOUNT ON;
    BEGIN TRY
        BEGIN TRANSACTION;

        DECLARE @ActorRole NVARCHAR(20);
        DECLARE @ReceivingNumber NVARCHAR(40);
        DECLARE @PurchaseOrderId INT;
        DECLARE @CurrentStock INT;
        DECLARE @RestockThreshold INT;
        DECLARE @NewStock INT;
        DECLARE @RestockFlag BIT = 0;

        SELECT @ActorRole = RoleName
        FROM dbo.Employees
        WHERE EmployeeId = @PerformedById AND IsActive = 1;

        IF @ActorRole IS NULL OR @ActorRole NOT IN (N'Admin', N'Staff')
            THROW 50014, 'Only an active Admin or Staff user can receive delivery items.', 1;

        SELECT @ReceivingNumber = ReceivingNumber,
               @PurchaseOrderId = PurchaseOrderId
        FROM dbo.Deliveries
        WHERE DeliveryId = @DeliveryId;

        IF @ReceivingNumber IS NULL
            THROW 50007, 'Delivery record not found.', 1;

        SELECT @CurrentStock = CurrentStockQty,
               @RestockThreshold = RestockThreshold
        FROM dbo.Items
        WHERE ItemId = @ItemId;

        IF @CurrentStock IS NULL
            THROW 50008, 'Item not found.', 1;

        INSERT INTO dbo.DeliveryItems (
            DeliveryId, ItemId, QtyExpected, QtyAccepted, QtyRejectedOrShort, ConditionStatus, VarianceNotes
        )
        VALUES (
            @DeliveryId, @ItemId, @QtyExpected, @QtyAccepted, @QtyRejectedOrShort, @ConditionStatus, @VarianceNotes
        );

        IF @QtyAccepted > 0
        BEGIN
            SET @NewStock = @CurrentStock + @QtyAccepted;
            IF @NewStock <= @RestockThreshold
                SET @RestockFlag = 1;

            UPDATE dbo.Items
            SET CurrentStockQty = @NewStock
            WHERE ItemId = @ItemId;

            INSERT INTO dbo.InventoryTransactions (
                TransactionType, ItemId, QtyChange, ReferenceNumber, PerformedById, TriggeredRestockFlag
            )
            VALUES (
                N'Receiving', @ItemId, @QtyAccepted, @ReceivingNumber, @PerformedById, @RestockFlag
            );
        END;

        IF @PurchaseOrderId IS NOT NULL
        BEGIN
            UPDATE dbo.PurchaseOrderItems
            SET QtyReceivedCumulative = QtyReceivedCumulative + @QtyAccepted,
                RemainingUndeliveredQty = CASE
                    WHEN (QtyOrdered - (QtyReceivedCumulative + @QtyAccepted)) < 0 THEN 0
                    ELSE QtyOrdered - (QtyReceivedCumulative + @QtyAccepted)
                END
            WHERE PurchaseOrderId = @PurchaseOrderId
              AND ItemId = @ItemId;
        END;

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

-- 3. Log Delivery Discrepancy & Notify Branch Admin (Admin or Staff)
CREATE OR ALTER PROCEDURE dbo.usp_LogDeliveryDiscrepancy
    @DeliveryId INT,
    @ItemId INT = NULL,
    @DiscrepancyNotes NVARCHAR(255),
    @PerformedById INT
AS
BEGIN
    SET NOCOUNT ON;
    BEGIN TRY
        BEGIN TRANSACTION;

        DECLARE @ActorRole NVARCHAR(20);
        DECLARE @ReceivingNumber NVARCHAR(40);

        SELECT @ActorRole = RoleName
        FROM dbo.Employees
        WHERE EmployeeId = @PerformedById AND IsActive = 1;

        IF @ActorRole IS NULL OR @ActorRole NOT IN (N'Admin', N'Staff')
            THROW 50020, 'Only an active Admin or Staff user can log a delivery discrepancy.', 1;

        SELECT @ReceivingNumber = ReceivingNumber
        FROM dbo.Deliveries
        WHERE DeliveryId = @DeliveryId;

        IF @ReceivingNumber IS NULL
            THROW 50021, 'Delivery record not found.', 1;

        UPDATE dbo.Deliveries
        SET ShipmentStatus = N'Discrepancy'
        WHERE DeliveryId = @DeliveryId;

        IF OBJECT_ID(N'dbo.Notifications', N'U') IS NOT NULL
        BEGIN
            INSERT INTO dbo.Notifications (
                Title, Message, Category, ReferenceNumber, ItemId, PerformedById
            )
            VALUES (
                N'Branch Delivery Discrepancy Flagged',
                CONCAT(N'Delivery ', @ReceivingNumber, N' flagged for Admin review: ', @DiscrepancyNotes),
                N'ShortageHold',
                @ReceivingNumber,
                @ItemId,
                @PerformedById
            );
        END;

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

-- 4. Finalize Delivery Status & Trigger Branch Low-Stock Notifications (Admin only)
CREATE OR ALTER PROCEDURE dbo.usp_FinalizeDelivery
    @DeliveryId INT,
    @FinalShipmentStatus NVARCHAR(30), -- 'Completed' or 'Partial'
    @AdminId INT
AS
BEGIN
    SET NOCOUNT ON;
    BEGIN TRY
        BEGIN TRANSACTION;

        DECLARE @ActorRole NVARCHAR(20);
        DECLARE @ReceivingNumber NVARCHAR(40);

        SELECT @ActorRole = RoleName
        FROM dbo.Employees
        WHERE EmployeeId = @AdminId AND IsActive = 1;

        IF @ActorRole IS NULL OR @ActorRole <> N'Admin'
            THROW 50022, 'Only an active Admin can finalize a delivery.', 1;

        SELECT @ReceivingNumber = ReceivingNumber
        FROM dbo.Deliveries
        WHERE DeliveryId = @DeliveryId;

        IF @ReceivingNumber IS NULL
            THROW 50023, 'Delivery record not found.', 1;

        IF @FinalShipmentStatus NOT IN (N'Completed', N'Partial')
            THROW 50024, 'Invalid shipment status. Use Completed or Partial.', 1;

        UPDATE dbo.Deliveries
        SET ShipmentStatus = @FinalShipmentStatus
        WHERE DeliveryId = @DeliveryId;

        IF OBJECT_ID(N'dbo.Notifications', N'U') IS NOT NULL
        BEGIN
            INSERT INTO dbo.Notifications (
                Title, Message, Category, ReferenceNumber, ItemId, PerformedById
            )
            SELECT
                N'Branch Low Stock Alert After Delivery',
                CONCAT(i.ItemName, N' is at ', i.CurrentStockQty, N' ', i.UnitOfMeasure, N' (Threshold: ', i.RestockThreshold, N').'),
                N'LowStock',
                @ReceivingNumber,
                i.ItemId,
                @AdminId
            FROM dbo.DeliveryItems di
            INNER JOIN dbo.Items i ON i.ItemId = di.ItemId
            WHERE di.DeliveryId = @DeliveryId
              AND i.CurrentStockQty <= i.RestockThreshold;
        END;

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO