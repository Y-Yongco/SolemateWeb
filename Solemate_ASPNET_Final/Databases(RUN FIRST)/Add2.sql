USE SolemateDB;
GO

-- 1. Align Employees roles strictly to Admin and Staff
IF EXISTS (
    SELECT 1
    FROM sys.check_constraints
    WHERE name = N'CHK_Employees_RoleName'
      AND parent_object_id = OBJECT_ID(N'dbo.Employees')
)
BEGIN
    ALTER TABLE dbo.Employees DROP CONSTRAINT CHK_Employees_RoleName;
END;
GO

-- Normalize any legacy 'Manager' rows to 'Staff' before applying Admin/Staff check
UPDATE dbo.Employees
SET RoleName = N'Staff'
WHERE RoleName NOT IN (N'Admin', N'Staff') OR RoleName IS NULL;
GO

ALTER TABLE dbo.Employees
ADD CONSTRAINT CHK_Employees_RoleName CHECK (RoleName IN (N'Admin', N'Staff'));
GO

-- 2. Ensure Accounts, Requisition fields, Restocks, Alerts, and WorkflowLog exist
IF OBJECT_ID(N'dbo.SolemateAccounts', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.SolemateAccounts (
        AccountId INT IDENTITY(1,1) PRIMARY KEY,
        EmployeeId INT NOT NULL UNIQUE,
        Username NVARCHAR(50) NOT NULL UNIQUE,
        PasswordHash NVARCHAR(255) NOT NULL,
        PasswordSalt NVARCHAR(255) NOT NULL,
        IsLocked BIT NOT NULL DEFAULT 0,
        CreatedAt DATETIME2 NOT NULL DEFAULT GETDATE(),
        CONSTRAINT FK_SolemateAccounts_Employee FOREIGN KEY (EmployeeId) REFERENCES dbo.Employees(EmployeeId)
    );
END;
GO

IF COL_LENGTH(N'dbo.SolemateAccounts', N'IsLocked') IS NULL
BEGIN
    ALTER TABLE dbo.SolemateAccounts ADD IsLocked BIT NOT NULL DEFAULT 0;
END;
GO

IF COL_LENGTH(N'dbo.Requisitions', N'Remarks') IS NULL
BEGIN
    ALTER TABLE dbo.Requisitions ADD Remarks NVARCHAR(255) NULL;
END;
GO

IF OBJECT_ID(N'dbo.SolemateRestocks', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.SolemateRestocks (
        RestockId INT IDENTITY(1,1) PRIMARY KEY,
        RequisitionId INT NOT NULL UNIQUE,
        ItemId INT NOT NULL,
        QuantityNeeded INT NOT NULL CHECK (QuantityNeeded >= 0),
        QuantityReceived INT NOT NULL DEFAULT 0 CHECK (QuantityReceived >= 0),
        Status NVARCHAR(30) NOT NULL DEFAULT N'PendingRestock',
        CreatedAt DATETIME2 NOT NULL DEFAULT GETDATE(),
        CONSTRAINT FK_SolemateRestocks_Req FOREIGN KEY (RequisitionId) REFERENCES dbo.Requisitions(RequisitionId),
        CONSTRAINT FK_SolemateRestocks_Item FOREIGN KEY (ItemId) REFERENCES dbo.Items(ItemId)
    );
END;
GO

IF OBJECT_ID(N'dbo.SolemateWorkflowLog', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.SolemateWorkflowLog (
        LogId INT IDENTITY(1,1) PRIMARY KEY,
        ModuleName NVARCHAR(40) NOT NULL DEFAULT N'System',
        PerformedById INT NULL,
        Description NVARCHAR(500) NOT NULL,
        CreatedAt DATETIME2 NOT NULL DEFAULT GETDATE(),
        CONSTRAINT FK_WorkflowLog_Employee FOREIGN KEY (PerformedById) REFERENCES dbo.Employees(EmployeeId)
    );
END;
GO

IF COL_LENGTH(N'dbo.SolemateWorkflowLog', N'ModuleName') IS NULL
BEGIN
    ALTER TABLE dbo.SolemateWorkflowLog ADD ModuleName NVARCHAR(40) NOT NULL DEFAULT N'System';
END;
GO

IF COL_LENGTH(N'dbo.SolemateWorkflowLog', N'PerformedById') IS NULL
BEGIN
    ALTER TABLE dbo.SolemateWorkflowLog ADD PerformedById INT NULL;
END;
GO

-- 3. Ensure Notifications table has all columns used across modules
IF OBJECT_ID(N'dbo.Notifications', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.Notifications (
        NotificationId INT IDENTITY(1,1) PRIMARY KEY,
        Title NVARCHAR(140) NOT NULL,
        Message NVARCHAR(500) NOT NULL,
        Category NVARCHAR(40) NOT NULL,
        ReferenceNumber NVARCHAR(60) NULL,
        ItemId INT NULL,
        PerformedById INT NULL,
        TargetRole NVARCHAR(20) NULL, -- NULL/All, Admin, Staff
        IsRead BIT NOT NULL DEFAULT 0,
        CreatedAt DATETIME2 NOT NULL DEFAULT GETDATE(),
        CONSTRAINT FK_Notifications_Item FOREIGN KEY (ItemId) REFERENCES dbo.Items(ItemId),
        CONSTRAINT FK_Notifications_Employee FOREIGN KEY (PerformedById) REFERENCES dbo.Employees(EmployeeId)
    );
END;
GO

IF COL_LENGTH(N'dbo.Notifications', N'TargetRole') IS NULL
BEGIN
    ALTER TABLE dbo.Notifications ADD TargetRole NVARCHAR(20) NULL;
END;
GO

-- 4. Set sensible default RestockThresholds on sample items if still 0
UPDATE dbo.Items SET RestockThreshold = 5 WHERE ItemName = N'Shoes' AND RestockThreshold = 0;
UPDATE dbo.Items SET RestockThreshold = 10 WHERE ItemName = N'Shoe Box' AND RestockThreshold = 0;
UPDATE dbo.Items SET RestockThreshold = 10 WHERE ItemName = N'Shoelaces' AND RestockThreshold = 0;
UPDATE dbo.Items SET RestockThreshold = 5 WHERE ItemName = N'Cleaning Kit' AND RestockThreshold = 0;
GO

-- 5. Create Requisition & notify Admin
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

        COMMIT TRANSACTION;
        SELECT @RequisitionId AS CreatedRequisitionId;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

-- 6. Admin Review of Requisition (Approve -> Stock check/release or restock; Reject -> For Revision)
CREATE OR ALTER PROCEDURE dbo.usp_ReviewRequisition
    @RequisitionId INT,
    @ReviewerId INT,
    @IsApproved BIT,
    @Remarks NVARCHAR(255) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    BEGIN TRY
        BEGIN TRANSACTION;

        DECLARE @ReviewerRole NVARCHAR(20);
        DECLARE @ReqNumber NVARCHAR(40);
        DECLARE @RequesterId INT;
        DECLARE @ItemId INT;
        DECLARE @ItemName NVARCHAR(120);
        DECLARE @QtyReq INT;
        DECLARE @CurrentStock INT;
        DECLARE @Threshold INT;
        DECLARE @Shortage INT;
        DECLARE @NewStock INT;
        DECLARE @RestockFlag BIT = 0;

        SELECT @ReviewerRole = RoleName
        FROM dbo.Employees
        WHERE EmployeeId = @ReviewerId AND IsActive = 1;

        IF @ReviewerRole IS NULL
            THROW 50011, 'Reviewer employee not found or inactive.', 1;

        IF @ReviewerRole <> N'Admin'
            THROW 50012, 'Only an Admin can approve or return a requisition.', 1;

        SELECT @ReqNumber = RequisitionNumber, @RequesterId = RequestedById
        FROM dbo.Requisitions
        WHERE RequisitionId = @RequisitionId;

        IF @ReqNumber IS NULL
            THROW 50002, 'Requisition not found.', 1;

        SELECT TOP 1
            @ItemId = RI.ItemId,
            @QtyReq = RI.QtyRequested - RI.QtyReleased,
            @ItemName = I.ItemName,
            @CurrentStock = I.CurrentStockQty,
            @Threshold = I.RestockThreshold
        FROM dbo.RequisitionItems RI
        INNER JOIN dbo.Items I ON I.ItemId = RI.ItemId
        WHERE RI.RequisitionId = @RequisitionId;

        IF @IsApproved = 1
        BEGIN
            IF @CurrentStock >= @QtyReq AND @QtyReq > 0
            BEGIN
                SET @NewStock = @CurrentStock - @QtyReq;
                IF @NewStock <= @Threshold SET @RestockFlag = 1;

                UPDATE dbo.Items
                SET CurrentStockQty = @NewStock
                WHERE ItemId = @ItemId;

                UPDATE dbo.RequisitionItems
                SET QtyReleased = QtyReleased + @QtyReq,
                    StockAvailableFlag = 1
                WHERE RequisitionId = @RequisitionId AND ItemId = @ItemId;

                UPDATE dbo.Requisitions
                SET ApprovedById = @ReviewerId,
                    Remarks = @Remarks,
                    ApprovalStatus = N'Approved',
                    FulfillmentStatus = N'Completed'
                WHERE RequisitionId = @RequisitionId;

                INSERT INTO dbo.InventoryTransactions (
                    TransactionType, ItemId, QtyChange, ReferenceNumber, PerformedById, TriggeredRestockFlag
                )
                VALUES (
                    N'Releasing', @ItemId, -@QtyReq, @ReqNumber, @ReviewerId, @RestockFlag
                );

                IF @RestockFlag = 1
                BEGIN
                    INSERT INTO dbo.Notifications (Title, Message, Category, ReferenceNumber, ItemId, PerformedById, TargetRole)
                    VALUES (
                        N'Low Stock Alert After Requisition Release',
                        CONCAT(@ItemName, N' dropped to ', @NewStock, N' (Threshold: ', @Threshold, N').'),
                        N'LowStock',
                        @ReqNumber,
                        @ItemId,
                        @ReviewerId,
                        N'Admin'
                    );
                END;

                INSERT INTO dbo.Notifications (Title, Message, Category, ReferenceNumber, ItemId, PerformedById, TargetRole)
                VALUES (
                    N'Requisition Approved & Released',
                    CONCAT(@ReqNumber, N' approved and ', @QtyReq, N' ', @ItemName, N' released.'),
                    N'RequisitionApproved',
                    @ReqNumber,
                    @ItemId,
                    @ReviewerId,
                    N'Staff'
                );
            END
            ELSE
            BEGIN
                SET @Shortage = CASE WHEN (@QtyReq - @CurrentStock) > 0 THEN (@QtyReq - @CurrentStock) ELSE @QtyReq END;

                UPDATE dbo.RequisitionItems
                SET StockAvailableFlag = 0
                WHERE RequisitionId = @RequisitionId AND ItemId = @ItemId;

                UPDATE dbo.Requisitions
                SET ApprovedById = @ReviewerId,
                    Remarks = @Remarks,
                    ApprovalStatus = N'Approved',
                    FulfillmentStatus = N'PendingRestock'
                WHERE RequisitionId = @RequisitionId;

                IF NOT EXISTS (SELECT 1 FROM dbo.SolemateRestocks WHERE RequisitionId = @RequisitionId)
                BEGIN
                    INSERT INTO dbo.SolemateRestocks (RequisitionId, ItemId, QuantityNeeded, QuantityReceived, Status)
                    VALUES (@RequisitionId, @ItemId, @Shortage, 0, N'PendingRestock');
                END;

                INSERT INTO dbo.Notifications (Title, Message, Category, ReferenceNumber, ItemId, PerformedById, TargetRole)
                VALUES (
                    N'Insufficient Stock — Restock Initiated',
                    CONCAT(@ReqNumber, N' approved but ', @ItemName, N' is short by ', @Shortage, N'. Restock initiated.'),
                    N'ShortageHold',
                    @ReqNumber,
                    @ItemId,
                    @ReviewerId,
                    N'Admin'
                );
            END;
        END
        ELSE
        BEGIN
            UPDATE dbo.Requisitions
            SET ApprovedById = @ReviewerId,
                Remarks = COALESCE(NULLIF(LTRIM(RTRIM(@Remarks)), N''), N'Returned for revision'),
                ApprovalStatus = N'ReturnedForRevision',
                FulfillmentStatus = N'Open'
            WHERE RequisitionId = @RequisitionId;

            INSERT INTO dbo.Notifications (Title, Message, Category, ReferenceNumber, ItemId, PerformedById, TargetRole)
            VALUES (
                N'Requisition Returned For Revision',
                CONCAT(@ReqNumber, N' was marked For Revision: ', COALESCE(NULLIF(LTRIM(RTRIM(@Remarks)), N''), N'Please revise and resubmit.')),
                N'ForRevision',
                @ReqNumber,
                @ItemId,
                @ReviewerId,
                N'Staff'
            );
        END;

        INSERT INTO dbo.SolemateWorkflowLog (ModuleName, PerformedById, Description)
        VALUES (
            N'Requisition',
            @ReviewerId,
            CONCAT(N'Reviewed ', @ReqNumber, N' (Approved=', @IsApproved, N')')
        );

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

-- 7. Create Delivery Header (Staff or Admin)
CREATE OR ALTER PROCEDURE dbo.usp_CreateDelivery
    @ReceivingNumber NVARCHAR(40),
    @DeliverySourceType NVARCHAR(30), -- 'Supplier', 'Branch', 'Internal'
    @PurchaseOrderId INT = NULL,
    @RequisitionId INT = NULL,
    @SupplierId INT = NULL,
    @DriverId INT = NULL,
    @ReceivedById INT,
    @DateReceived DATE
AS
BEGIN
    SET NOCOUNT ON;
    BEGIN TRY
        BEGIN TRANSACTION;

        DECLARE @ActorRole NVARCHAR(20);
        DECLARE @DeliveryId INT;

        SELECT @ActorRole = RoleName
        FROM dbo.Employees
        WHERE EmployeeId = @ReceivedById AND IsActive = 1;

        IF @ActorRole IS NULL OR @ActorRole NOT IN (N'Admin', N'Staff')
            THROW 50030, 'Only an active Admin or Staff user can log a delivery.', 1;

        IF @DeliverySourceType NOT IN (N'Supplier', N'Branch', N'Internal')
            THROW 50031, 'Invalid DeliverySourceType. Use Supplier, Branch, or Internal.', 1;

        INSERT INTO dbo.Deliveries (
            ReceivingNumber, DeliverySourceType, PurchaseOrderId, RequisitionId,
            SupplierId, DriverId, ReceivedById, DateReceived, ShipmentStatus
        )
        VALUES (
            @ReceivingNumber, @DeliverySourceType, @PurchaseOrderId, @RequisitionId,
            @SupplierId, @DriverId, @ReceivedById, @DateReceived, N'In Transit'
        );

        SET @DeliveryId = SCOPE_IDENTITY();

        INSERT INTO dbo.SolemateWorkflowLog (ModuleName, PerformedById, Description)
        VALUES (N'Delivery', @ReceivedById, CONCAT(N'Logged incoming delivery ', @ReceivingNumber, N' (In Transit)'));

        COMMIT TRANSACTION;
        SELECT @DeliveryId AS CreatedDeliveryId;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO