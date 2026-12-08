IF DB_ID(N'SolemateDB') IS NULL
BEGIN
    CREATE DATABASE SolemateDB;
END;
GO

USE SolemateDB;
GO

-- =============================================
-- 1. MASTER / REFERENCE TABLES
-- =============================================
IF OBJECT_ID(N'dbo.Employees', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.Employees (
        EmployeeId INT IDENTITY(1,1) PRIMARY KEY,
        FullName NVARCHAR(120) NOT NULL,
        RoleName NVARCHAR(20) NOT NULL,
        IsActive BIT NOT NULL DEFAULT 1,
        CONSTRAINT CHK_Employees_RoleName CHECK (RoleName IN (N'Admin', N'Staff'))
    );
END;
ELSE
BEGIN
    -- Ensure RoleName check constraint exists if table already existed
    IF NOT EXISTS (
        SELECT 1
        FROM sys.check_constraints
        WHERE name = N'CHK_Employees_RoleName'
          AND parent_object_id = OBJECT_ID(N'dbo.Employees')
    )
    BEGIN
        ALTER TABLE dbo.Employees
        ADD CONSTRAINT CHK_Employees_RoleName CHECK (RoleName IN (N'Admin', N'Staff'));
    END;

    IF COL_LENGTH(N'dbo.Employees', N'IsActive') IS NULL
    BEGIN
        ALTER TABLE dbo.Employees
        ADD IsActive BIT NOT NULL DEFAULT 1;
    END;
END;
GO

IF OBJECT_ID(N'dbo.Suppliers', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.Suppliers (
        SupplierId INT IDENTITY(1,1) PRIMARY KEY,
        SupplierName NVARCHAR(120) NOT NULL,
        Address NVARCHAR(255) NULL,
        ContactInfo NVARCHAR(120) NULL
    );
END;
GO

IF OBJECT_ID(N'dbo.Items', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.Items (
        ItemId INT IDENTITY(1,1) PRIMARY KEY,
        ItemName NVARCHAR(120) NOT NULL UNIQUE,
        UnitOfMeasure NVARCHAR(20) NOT NULL,
        DefaultUnitCost DECIMAL(12,2) NOT NULL DEFAULT 0.00,
        RestockThreshold INT NOT NULL DEFAULT 0,
        CurrentStockQty INT NOT NULL DEFAULT 0
    );
END;
GO

-- =============================================
-- 2. REQUISITION PROCESS TABLES
-- =============================================
IF OBJECT_ID(N'dbo.Requisitions', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.Requisitions (
        RequisitionId INT IDENTITY(1,1) PRIMARY KEY,
        RequisitionNumber NVARCHAR(40) NOT NULL UNIQUE,
        RequestDate DATETIME2 NOT NULL DEFAULT GETDATE(),
        RequestedById INT NOT NULL,
        ApprovedById INT NULL,
        Reason NVARCHAR(255) NULL,
        ApprovalStatus NVARCHAR(30) NOT NULL DEFAULT N'Pending', -- Pending, Approved, ReturnedForRevision
        FulfillmentStatus NVARCHAR(30) NOT NULL DEFAULT N'Open', -- Open, PendingRestock, PartiallyReleased, Completed, Closed
        CONSTRAINT FK_Requisitions_RequestedBy FOREIGN KEY (RequestedById) REFERENCES dbo.Employees(EmployeeId),
        CONSTRAINT FK_Requisitions_ApprovedBy FOREIGN KEY (ApprovedById) REFERENCES dbo.Employees(EmployeeId)
    );
END;
GO

IF OBJECT_ID(N'dbo.RequisitionItems', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.RequisitionItems (
        RequisitionItemId INT IDENTITY(1,1) PRIMARY KEY,
        RequisitionId INT NOT NULL,
        ItemId INT NOT NULL,
        SizeColorSpec NVARCHAR(80) NULL,
        QtyRequested INT NOT NULL,
        QtyReleased INT NOT NULL DEFAULT 0,
        StockAvailableFlag BIT NOT NULL DEFAULT 0,
        CONSTRAINT FK_RequisitionItems_Requisition FOREIGN KEY (RequisitionId) REFERENCES dbo.Requisitions(RequisitionId),
        CONSTRAINT FK_RequisitionItems_Item FOREIGN KEY (ItemId) REFERENCES dbo.Items(ItemId),
        CONSTRAINT CHK_RequisitionItems_QtyRequested CHECK (QtyRequested > 0),
        CONSTRAINT CHK_RequisitionItems_QtyReleased CHECK (QtyReleased >= 0)
    );
END;
GO

-- =============================================
-- 3. PURCHASING PROCESS TABLES
-- =============================================
IF OBJECT_ID(N'dbo.PurchaseOrders', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.PurchaseOrders (
        PurchaseOrderId INT IDENTITY(1,1) PRIMARY KEY,
        PoNumber NVARCHAR(40) NOT NULL UNIQUE,
        OrderDate DATE NOT NULL,
        SupplierId INT NOT NULL,
        PreparedById INT NOT NULL,
        ApprovedById INT NULL,
        BudgetValidated BIT NOT NULL DEFAULT 0,
        ApprovalStatus NVARCHAR(30) NOT NULL DEFAULT N'Pending', -- Pending, Approved, Rejected
        PoStatus NVARCHAR(30) NOT NULL DEFAULT N'Open', -- Open, PartiallyReceived, Completed, Cancelled
        CONSTRAINT FK_PurchaseOrders_Supplier FOREIGN KEY (SupplierId) REFERENCES dbo.Suppliers(SupplierId),
        CONSTRAINT FK_PurchaseOrders_PreparedBy FOREIGN KEY (PreparedById) REFERENCES dbo.Employees(EmployeeId),
        CONSTRAINT FK_PurchaseOrders_ApprovedBy FOREIGN KEY (ApprovedById) REFERENCES dbo.Employees(EmployeeId)
    );
END;
GO

IF OBJECT_ID(N'dbo.PurchaseOrderItems', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.PurchaseOrderItems (
        PoItemId INT IDENTITY(1,1) PRIMARY KEY,
        PurchaseOrderId INT NOT NULL,
        ItemId INT NOT NULL,
        QtyOrdered INT NOT NULL,
        UnitCost DECIMAL(12,2) NOT NULL,
        QtyReceivedCumulative INT NOT NULL DEFAULT 0,
        RemainingUndeliveredQty INT NOT NULL DEFAULT 0,
        CONSTRAINT FK_PurchaseOrderItems_PO FOREIGN KEY (PurchaseOrderId) REFERENCES dbo.PurchaseOrders(PurchaseOrderId),
        CONSTRAINT FK_PurchaseOrderItems_Item FOREIGN KEY (ItemId) REFERENCES dbo.Items(ItemId),
        CONSTRAINT CHK_PurchaseOrderItems_QtyOrdered CHECK (QtyOrdered > 0),
        CONSTRAINT CHK_PurchaseOrderItems_UnitCost CHECK (UnitCost >= 0),
        CONSTRAINT CHK_PurchaseOrderItems_QtyReceived CHECK (QtyReceivedCumulative >= 0),
        CONSTRAINT CHK_PurchaseOrderItems_Remaining CHECK (RemainingUndeliveredQty >= 0)
    );
END;
GO

-- =============================================
-- 4. DELIVERY & RECEIVING TABLES
-- =============================================
IF OBJECT_ID(N'dbo.Deliveries', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.Deliveries (
        DeliveryId INT IDENTITY(1,1) PRIMARY KEY,
        ReceivingNumber NVARCHAR(40) NOT NULL UNIQUE,
        DeliverySourceType NVARCHAR(30) NOT NULL, -- Supplier, Headquarters
        PurchaseOrderId INT NULL,
        RequisitionId INT NULL,
        SupplierId INT NULL,
        DriverId INT NULL,
        ReceivedById INT NOT NULL,
        CheckedById INT NULL,
        DateReceived DATE NOT NULL,
        ShipmentStatus NVARCHAR(30) NOT NULL DEFAULT N'In Transit', -- In Transit, Completed, Partial, Discrepancy
        CONSTRAINT FK_Deliveries_PO FOREIGN KEY (PurchaseOrderId) REFERENCES dbo.PurchaseOrders(PurchaseOrderId),
        CONSTRAINT FK_Deliveries_Requisition FOREIGN KEY (RequisitionId) REFERENCES dbo.Requisitions(RequisitionId),
        CONSTRAINT FK_Deliveries_Supplier FOREIGN KEY (SupplierId) REFERENCES dbo.Suppliers(SupplierId),
        CONSTRAINT FK_Deliveries_Driver FOREIGN KEY (DriverId) REFERENCES dbo.Employees(EmployeeId),
        CONSTRAINT FK_Deliveries_ReceivedBy FOREIGN KEY (ReceivedById) REFERENCES dbo.Employees(EmployeeId),
        CONSTRAINT FK_Deliveries_CheckedBy FOREIGN KEY (CheckedById) REFERENCES dbo.Employees(EmployeeId)
    );
END;
GO

IF OBJECT_ID(N'dbo.DeliveryItems', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.DeliveryItems (
        DeliveryItemId INT IDENTITY(1,1) PRIMARY KEY,
        DeliveryId INT NOT NULL,
        ItemId INT NOT NULL,
        QtyExpected INT NOT NULL,
        QtyAccepted INT NOT NULL DEFAULT 0,
        QtyRejectedOrShort INT NOT NULL DEFAULT 0,
        ConditionStatus NVARCHAR(50) NULL, -- Good, Lacking, Damaged, Partial
        VarianceNotes NVARCHAR(255) NULL,
        CONSTRAINT FK_DeliveryItems_Delivery FOREIGN KEY (DeliveryId) REFERENCES dbo.Deliveries(DeliveryId),
        CONSTRAINT FK_DeliveryItems_Item FOREIGN KEY (ItemId) REFERENCES dbo.Items(ItemId),
        CONSTRAINT CHK_DeliveryItems_QtyExpected CHECK (QtyExpected >= 0),
        CONSTRAINT CHK_DeliveryItems_QtyAccepted CHECK (QtyAccepted >= 0),
        CONSTRAINT CHK_DeliveryItems_QtyRejectedOrShort CHECK (QtyRejectedOrShort >= 0)
    );
END;
GO

-- =============================================
-- 5. INVENTORY MOVEMENT LOG
-- =============================================
IF OBJECT_ID(N'dbo.InventoryTransactions', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.InventoryTransactions (
        TransactionId INT IDENTITY(1,1) PRIMARY KEY,
        TransactionType NVARCHAR(30) NOT NULL, -- Receiving, Releasing, Adjustment
        ItemId INT NOT NULL,
        QtyChange INT NOT NULL,
        ReferenceNumber NVARCHAR(60) NULL,
        PerformedById INT NOT NULL,
        TransactionTimestamp DATETIME2 NOT NULL DEFAULT GETDATE(),
        TriggeredRestockFlag BIT NOT NULL DEFAULT 0,
        CONSTRAINT FK_InventoryTransactions_Item FOREIGN KEY (ItemId) REFERENCES dbo.Items(ItemId),
        CONSTRAINT FK_InventoryTransactions_PerformedBy FOREIGN KEY (PerformedById) REFERENCES dbo.Employees(EmployeeId)
    );
END;
GO

-- =============================================
-- 6. SEED DEFAULT ADMIN & STAFF USERS (IDEMPOTENT)
-- =============================================
IF NOT EXISTS (SELECT 1 FROM dbo.Employees WHERE FullName = N'System Admin' AND RoleName = N'Admin')
BEGIN
    INSERT INTO dbo.Employees (FullName, RoleName, IsActive)
    VALUES (N'System Admin', N'Admin', 1);
END;

IF NOT EXISTS (SELECT 1 FROM dbo.Employees WHERE FullName = N'Inventory Staff' AND RoleName = N'Staff')
BEGIN
    INSERT INTO dbo.Employees (FullName, RoleName, IsActive)
    VALUES (N'Inventory Staff', N'Staff', 1);
END;
GO

-- =============================================
-- 7. STORED PROCEDURES (CREATE OR ALTER)
-- =============================================

-- A. Create Requisition with an initial item line (Admin or Staff)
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

        DECLARE @ActorRole NVARCHAR(20);
        DECLARE @RequisitionId INT;
        DECLARE @AvailableStock INT;
        DECLARE @StockFlag BIT = 0;

        SELECT @ActorRole = RoleName
        FROM dbo.Employees
        WHERE EmployeeId = @RequestedById AND IsActive = 1;

        IF @ActorRole IS NULL OR @ActorRole NOT IN (N'Admin', N'Staff')
            THROW 50010, 'Requester must be an active Admin or Staff employee.', 1;

        SELECT @AvailableStock = CurrentStockQty
        FROM dbo.Items
        WHERE ItemId = @ItemId;

        IF @AvailableStock IS NULL
            THROW 50001, 'Selected item does not exist.', 1;

        IF @AvailableStock >= @QtyRequested
            SET @StockFlag = 1;

        INSERT INTO dbo.Requisitions (RequisitionNumber, RequestedById, Reason, ApprovalStatus, FulfillmentStatus)
        VALUES (@RequisitionNumber, @RequestedById, @Reason, N'Pending', N'Open');

        SET @RequisitionId = SCOPE_IDENTITY();

        INSERT INTO dbo.RequisitionItems (RequisitionId, ItemId, SizeColorSpec, QtyRequested, QtyReleased, StockAvailableFlag)
        VALUES (@RequisitionId, @ItemId, @SizeColorSpec, @QtyRequested, 0, @StockFlag);

        COMMIT TRANSACTION;
        SELECT @RequisitionId AS CreatedRequisitionId;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

-- B. Admin Review of Requisition (Only Admin allowed)
CREATE OR ALTER PROCEDURE dbo.usp_ReviewRequisition
    @RequisitionId INT,
    @ReviewerId INT,
    @IsApproved BIT
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @ReviewerRole NVARCHAR(20);

    SELECT @ReviewerRole = RoleName
    FROM dbo.Employees
    WHERE EmployeeId = @ReviewerId AND IsActive = 1;

    IF @ReviewerRole IS NULL
        THROW 50011, 'Reviewer employee not found or inactive.', 1;

    IF @ReviewerRole <> N'Admin'
        THROW 50012, 'Only an Admin can approve or return a requisition.', 1;

    IF NOT EXISTS (SELECT 1 FROM dbo.Requisitions WHERE RequisitionId = @RequisitionId)
        THROW 50002, 'Requisition not found.', 1;

    IF @IsApproved = 1
    BEGIN
        UPDATE dbo.Requisitions
        SET ApprovedById = @ReviewerId,
            ApprovalStatus = N'Approved',
            FulfillmentStatus = CASE
                WHEN EXISTS (
                    SELECT 1 FROM dbo.RequisitionItems WHERE RequisitionId = @RequisitionId AND StockAvailableFlag = 0
                ) THEN N'PendingRestock'
                ELSE N'Open'
            END
        WHERE RequisitionId = @RequisitionId;
    END
    ELSE
    BEGIN
        UPDATE dbo.Requisitions
        SET ApprovedById = @ReviewerId,
            ApprovalStatus = N'ReturnedForRevision',
            FulfillmentStatus = N'Closed'
        WHERE RequisitionId = @RequisitionId;
    END;
END;
GO

-- C. Process Inventory Receiving or Releasing (Admin or Staff)
CREATE OR ALTER PROCEDURE dbo.usp_ProcessInventoryTransaction
    @TransactionType NVARCHAR(30), -- 'Receiving' or 'Releasing'
    @ItemId INT,
    @Quantity INT,
    @ReferenceNumber NVARCHAR(60),
    @PerformedById INT
AS
BEGIN
    SET NOCOUNT ON;
    BEGIN TRY
        BEGIN TRANSACTION;

        IF @Quantity <= 0
            THROW 50003, 'Quantity must be greater than zero.', 1;

        DECLARE @ActorRole NVARCHAR(20);
        DECLARE @CurrentStock INT;
        DECLARE @RestockThreshold INT;
        DECLARE @NewStock INT;
        DECLARE @QtyChange INT;
        DECLARE @RestockFlag BIT = 0;

        SELECT @ActorRole = RoleName
        FROM dbo.Employees
        WHERE EmployeeId = @PerformedById AND IsActive = 1;

        IF @ActorRole IS NULL OR @ActorRole NOT IN (N'Admin', N'Staff')
            THROW 50013, 'Only an active Admin or Staff user can process inventory transactions.', 1;

        SELECT @CurrentStock = CurrentStockQty,
               @RestockThreshold = RestockThreshold
        FROM dbo.Items
        WHERE ItemId = @ItemId;

        IF @CurrentStock IS NULL
            THROW 50004, 'Item not found.', 1;

        IF @TransactionType = N'Receiving'
        BEGIN
            SET @QtyChange = @Quantity;
            SET @NewStock = @CurrentStock + @Quantity;
        END
        ELSE IF @TransactionType = N'Releasing'
        BEGIN
            IF @CurrentStock < @Quantity
                THROW 50005, 'Insufficient stock for releasing transaction.', 1;

            SET @QtyChange = -@Quantity;
            SET @NewStock = @CurrentStock - @Quantity;
        END
        ELSE
            THROW 50006, 'Invalid TransactionType. Use Receiving or Releasing.', 1;

        IF @NewStock <= @RestockThreshold
            SET @RestockFlag = 1;

        UPDATE dbo.Items
        SET CurrentStockQty = @NewStock
        WHERE ItemId = @ItemId;

        INSERT INTO dbo.InventoryTransactions (
            TransactionType, ItemId, QtyChange, ReferenceNumber, PerformedById, TriggeredRestockFlag
        )
        VALUES (
            @TransactionType, @ItemId, @QtyChange, @ReferenceNumber, @PerformedById, @RestockFlag
        );

        COMMIT TRANSACTION;

        SELECT @NewStock AS UpdatedStockQty,
               @RestockFlag AS RestockAlertTriggered,
               @ActorRole AS PerformedByRole;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

-- D. Receive Delivery Line Item & Sync PO / Inventory Ledger (Admin or Staff)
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