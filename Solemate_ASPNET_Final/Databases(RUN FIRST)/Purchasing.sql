USE SolemateDB;
GO

-- =============================================
-- 8. PURCHASING DATABASE EXTENSION
-- =============================================

-- A. Connect Purchase Orders to Requisitions

IF COL_LENGTH(N'dbo.PurchaseOrders', N'RequisitionId') IS NULL
BEGIN
    ALTER TABLE dbo.PurchaseOrders
    ADD RequisitionId INT NULL;
END;
GO

IF NOT EXISTS (
    SELECT 1
    FROM sys.foreign_keys
    WHERE name = N'FK_PurchaseOrders_Requisition'
    AND parent_object_id = OBJECT_ID(N'dbo.PurchaseOrders')
)
BEGIN
    ALTER TABLE dbo.PurchaseOrders
    ADD CONSTRAINT FK_PurchaseOrders_Requisition
    FOREIGN KEY (RequisitionId)
    REFERENCES dbo.Requisitions(RequisitionId);
END;
GO

-- B. Prevent duplicate items within a purchase order

IF NOT EXISTS (
    SELECT 1
    FROM sys.indexes
    WHERE object_id = OBJECT_ID(N'dbo.PurchaseOrderItems')
    AND name = N'UX_PurchaseOrderItems_PO_Item'
)
BEGIN
    CREATE UNIQUE INDEX UX_PurchaseOrderItems_PO_Item
    ON dbo.PurchaseOrderItems(PurchaseOrderId, ItemId);
END;
GO

-- =============================================
-- 9. PURCHASING STORED PROCEDURES
-- =============================================

-- A. Add Purchase Order Item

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

        SELECT @Incoming = COALESCE(
            SUM(CONVERT(BIGINT, L.RemainingUndeliveredQty)), 0
        )
        FROM dbo.PurchaseOrderItems L
        INNER JOIN dbo.PurchaseOrders P
            ON P.PurchaseOrderId = L.PurchaseOrderId
        WHERE L.ItemId = @ItemId
        AND P.ApprovalStatus IN (N'Pending', N'Approved')
        AND P.PoStatus IN (N'Open', N'PartiallyReceived');

        IF @ReqId IS NOT NULL
        BEGIN
            IF NOT EXISTS (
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

            SELECT @Outstanding = COALESCE(
                SUM(CONVERT(BIGINT, QtyRequested) - QtyReleased), 0
            )
            FROM dbo.RequisitionItems
            WHERE RequisitionId = @ReqId
            AND ItemId = @ItemId;

            IF @Outstanding - @Stock - @Incoming < @QtyOrdered
                THROW 50107, 'Quantity exceeds the uncovered requisition shortage.', 1;
        END
        ELSE IF CONVERT(BIGINT, @Stock) + @Incoming > @Threshold
            THROW 50108, 'Stock and incoming orders already exceed the restock threshold.', 1;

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

-- B. Create Purchase Order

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

-- C. Validate Purchase Budget

CREATE OR ALTER PROCEDURE dbo.usp_ValidatePurchaseBudget
    @PurchaseOrderId INT,
    @ReviewerId INT,
    @BudgetValidated BIT
AS
BEGIN
    SET NOCOUNT ON;

    BEGIN TRY
        BEGIN TRANSACTION;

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

-- D. Approve or Reject Purchase Order

CREATE OR ALTER PROCEDURE dbo.usp_ReviewPurchaseOrder
    @PurchaseOrderId INT,
    @ReviewerId INT,
    @IsApproved BIT
AS
BEGIN
    SET NOCOUNT ON;

    BEGIN TRY
        BEGIN TRANSACTION;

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

-- E. Cancel Purchase Order

CREATE OR ALTER PROCEDURE dbo.usp_CancelPurchaseOrder
    @PurchaseOrderId INT,
    @ReviewerId INT
AS
BEGIN
    SET NOCOUNT ON;

    BEGIN TRY
        BEGIN TRANSACTION;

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
-------------------------
USE SolemateDB;
GO

-- Check RequisitionId column

SELECT
    COLUMN_NAME,
    DATA_TYPE,
    IS_NULLABLE
FROM INFORMATION_SCHEMA.COLUMNS
WHERE TABLE_SCHEMA = 'dbo'
AND TABLE_NAME = 'PurchaseOrders'
AND COLUMN_NAME = 'RequisitionId';

-- Check purchasing index

SELECT
    name AS IndexName,
    is_unique AS IsUnique
FROM sys.indexes
WHERE object_id = OBJECT_ID('dbo.PurchaseOrderItems')
AND name = 'UX_PurchaseOrderItems_PO_Item';
---------------------------
USE SolemateDB;
GO

IF COL_LENGTH(
    N'dbo.PurchaseOrders',
    N'RequisitionId'
) IS NULL
BEGIN
    ALTER TABLE dbo.PurchaseOrders
    ADD RequisitionId INT NULL;
END;
GO

IF NOT EXISTS (
    SELECT 1
    FROM sys.foreign_keys
    WHERE name = N'FK_PurchaseOrders_Requisition'
    AND parent_object_id =
        OBJECT_ID(N'dbo.PurchaseOrders')
)
BEGIN
    ALTER TABLE dbo.PurchaseOrders
    ADD CONSTRAINT FK_PurchaseOrders_Requisition
    FOREIGN KEY (RequisitionId)
    REFERENCES dbo.Requisitions(RequisitionId);
END;
GO
----------------------------------
USE SolemateDB;
GO

SELECT COLUMN_NAME, DATA_TYPE
FROM INFORMATION_SCHEMA.COLUMNS
WHERE TABLE_SCHEMA = 'dbo'
AND TABLE_NAME = 'PurchaseOrders';

SELECT name
FROM sys.tables
WHERE name IN (
    'PurchaseEstimates',
    'PurchaseFollowUps'
);

SELECT name
FROM sys.views
WHERE name = 'vw_PurchasingNeeds';

SELECT name
FROM sys.procedures
WHERE name IN (
    'usp_CreateDraftFromEstimate',
    'usp_MarkPurchaseOrderIssued',
    'usp_RecordPurchaseEstimate',
    'usp_RecordPurchaseFollowUp',
    'usp_ReviewPurchasingDraft',
    'usp_SavePurchasingSupplier'
);
-------------------------------
USE SolemateDB;
GO

SELECT
    @@SERVERNAME AS ServerName,
    DB_NAME() AS DatabaseName;

SELECT name AS TableName
FROM sys.tables
ORDER BY name;

SELECT name AS ProcedureName
FROM sys.procedures
ORDER BY name;

SELECT name AS ViewName
FROM sys.views;

SELECT COLUMN_NAME
FROM INFORMATION_SCHEMA.COLUMNS
WHERE TABLE_NAME = 'PurchaseOrders'
AND TABLE_SCHEMA = 'dbo';
---------------------------
USE SolemateDB;
GO

SELECT
    @@SERVERNAME AS ServerName,
    DB_NAME() AS DatabaseName;

SELECT
    OBJECT_ID('dbo.PurchaseEstimates') AS PurchaseEstimates,
    OBJECT_ID('dbo.PurchaseFollowUps') AS PurchaseFollowUps,
    OBJECT_ID('dbo.vw_PurchasingNeeds') AS PurchasingNeeds,
    OBJECT_ID('dbo.usp_RecordPurchaseEstimate') AS RecordEstimate,
    OBJECT_ID('dbo.usp_ReviewPurchasingDraft') AS ReviewDraft;
---------------------------
USE SolemateDB;
GO

-- =========================================
-- CREATE VENDOR ESTIMATES TABLE
-- =========================================

IF OBJECT_ID(N'dbo.PurchaseEstimates', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.PurchaseEstimates
    (
        EstimateId INT IDENTITY(1,1) PRIMARY KEY,

        SupplierId INT NOT NULL
            REFERENCES dbo.Suppliers(SupplierId),

        ItemId INT NOT NULL
            REFERENCES dbo.Items(ItemId),

        RequisitionId INT NULL
            REFERENCES dbo.Requisitions(RequisitionId),

        Qty INT NOT NULL CHECK (Qty > 0),

        UnitCost DECIMAL(12,2) NOT NULL
            CHECK (UnitCost >= 0),

        VendorReference NVARCHAR(80) NOT NULL,

        RecordedById INT NOT NULL
            REFERENCES dbo.Employees(EmployeeId),

        RecordedAt DATETIME2 NOT NULL
            DEFAULT GETDATE(),

        PurchaseOrderId INT NULL
            REFERENCES dbo.PurchaseOrders(PurchaseOrderId)
    );
END;
GO

-- =========================================
-- ADD MISSING PURCHASE ORDER COLUMNS
-- =========================================

IF COL_LENGTH('dbo.PurchaseOrders', 'AvailableBudget') IS NULL
BEGIN
    ALTER TABLE dbo.PurchaseOrders
    ADD AvailableBudget DECIMAL(18,2) NULL;
END;
GO

IF COL_LENGTH('dbo.PurchaseOrders', 'ApprovalLimit') IS NULL
BEGIN
    ALTER TABLE dbo.PurchaseOrders
    ADD ApprovalLimit DECIMAL(18,2) NULL;
END;
GO

IF COL_LENGTH('dbo.PurchaseOrders', 'ReviewNotes') IS NULL
BEGIN
    ALTER TABLE dbo.PurchaseOrders
    ADD ReviewNotes NVARCHAR(255) NULL;
END;
GO

IF COL_LENGTH('dbo.PurchaseOrders', 'IssuedAt') IS NULL
BEGIN
    ALTER TABLE dbo.PurchaseOrders
    ADD IssuedAt DATETIME2 NULL;
END;
GO

-- =========================================
-- CREATE PURCHASE FOLLOW-UP TABLE
-- =========================================

IF OBJECT_ID(N'dbo.PurchaseFollowUps', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.PurchaseFollowUps
    (
        FollowUpId INT IDENTITY(1,1) PRIMARY KEY,

        DeliveryItemId INT NOT NULL
            REFERENCES dbo.DeliveryItems(DeliveryItemId),

        ActionType NVARCHAR(30) NOT NULL
            CHECK
            (
                ActionType IN
                (
                    N'Replacement',
                    N'Adjustment',
                    N'Vendor contacted',
                    N'Resolved'
                )
            ),

        Notes NVARCHAR(255) NOT NULL,

        RecordedById INT NOT NULL
            REFERENCES dbo.Employees(EmployeeId),

        RecordedAt DATETIME2 NOT NULL
            DEFAULT GETDATE()
    );
END;
GO

PRINT 'Purchasing tables and columns created successfully.';
--------------------------------------------
USE SolemateDB;
GO

CREATE OR ALTER VIEW dbo.vw_PurchasingNeeds
AS

WITH Incoming AS
(
    SELECT
        L.ItemId,
        SUM(
            CONVERT(BIGINT, L.RemainingUndeliveredQty)
        ) AS Qty

    FROM dbo.PurchaseOrderItems L

    INNER JOIN dbo.PurchaseOrders P
        ON P.PurchaseOrderId = L.PurchaseOrderId

    WHERE P.ApprovalStatus IN
        (N'Pending', N'Approved')

    AND P.PoStatus IN
        (N'Open', N'PartiallyReceived')

    GROUP BY L.ItemId
),

Demand AS
(
    SELECT
        R.RequisitionId,
        RI.ItemId,

        SUM(
            CONVERT(BIGINT, RI.QtyRequested)
            - RI.QtyReleased
        ) AS Qty

    FROM dbo.Requisitions R

    INNER JOIN dbo.RequisitionItems RI
        ON RI.RequisitionId = R.RequisitionId

    WHERE R.ApprovalStatus = N'Approved'

    AND R.FulfillmentStatus IN
    (
        N'Open',
        N'PendingRestock',
        N'PartiallyReleased'
    )

    GROUP BY
        R.RequisitionId,
        RI.ItemId
)

SELECT
    D.RequisitionId,
    R.RequisitionNumber AS Source,
    I.ItemId,
    I.ItemName,
    I.CurrentStockQty,
    I.RestockThreshold,
    D.Qty AS OutstandingRequest,

    COALESCE(N.Qty, 0) AS IncomingQty,

    D.Qty
        - I.CurrentStockQty
        - COALESCE(N.Qty, 0)
        AS SuggestedQty,

    I.DefaultUnitCost

FROM Demand D

INNER JOIN dbo.Requisitions R
    ON R.RequisitionId = D.RequisitionId

INNER JOIN dbo.Items I
    ON I.ItemId = D.ItemId

LEFT JOIN Incoming N
    ON N.ItemId = I.ItemId

WHERE D.Qty >
    I.CurrentStockQty + COALESCE(N.Qty, 0)

UNION ALL

SELECT
    NULL,
    N'Restock',
    I.ItemId,
    I.ItemName,
    I.CurrentStockQty,
    I.RestockThreshold,
    NULL,
    COALESCE(N.Qty, 0),

    CASE
        WHEN I.RestockThreshold
             - I.CurrentStockQty
             - COALESCE(N.Qty, 0) > 0

        THEN I.RestockThreshold
             - I.CurrentStockQty
             - COALESCE(N.Qty, 0)

        ELSE 1
    END,

    I.DefaultUnitCost

FROM dbo.Items I

LEFT JOIN Incoming N
    ON N.ItemId = I.ItemId

WHERE I.CurrentStockQty + COALESCE(N.Qty, 0)
      <= I.RestockThreshold;
GO

PRINT 'Purchasing requirements view created successfully.';
--------------------------
USE SolemateDB;
GO

-- =========================================
-- RECORD VENDOR ESTIMATE
-- =========================================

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

            WHERE ItemId = @ItemId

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

-- =========================================
-- CREATE PURCHASE DRAFT FROM ESTIMATE
-- =========================================

CREATE OR ALTER PROCEDURE dbo.usp_CreateDraftFromEstimate
    @EstimateId INT,
    @PoNumber NVARCHAR(40),
    @ActorId INT
AS
BEGIN
    SET NOCOUNT ON;

    BEGIN TRY
        BEGIN TRANSACTION;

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

-- =========================================
-- REVIEW PURCHASE DRAFT AND VALIDATE BUDGET
-- =========================================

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

PRINT 'Vendor estimates and approval procedures created successfully.';
----------------------------------
USE SolemateDB;
GO

-- =========================================
-- ISSUE APPROVED PURCHASE ORDER
-- =========================================

CREATE OR ALTER PROCEDURE dbo.usp_MarkPurchaseOrderIssued
    @PurchaseOrderId INT,
    @ActorId INT
AS
BEGIN
    SET NOCOUNT ON;

    BEGIN TRY
        BEGIN TRANSACTION;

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

-- =========================================
-- ADD OR UPDATE SUPPLIER
-- =========================================

CREATE OR ALTER PROCEDURE dbo.usp_SavePurchasingSupplier
    @ActorId INT,
    @SupplierId INT = NULL,
    @Name NVARCHAR(120),
    @Address NVARCHAR(255),
    @Contact NVARCHAR(120)
AS
BEGIN
    SET NOCOUNT ON;

    BEGIN TRY
        BEGIN TRANSACTION;

        IF NOT EXISTS
        (
            SELECT 1
            FROM dbo.Employees

            WHERE EmployeeId = @ActorId
            AND IsActive = 1
            AND RoleName IN (N'Admin', N'Staff')
        )
            THROW 50200, 'Active employee required.', 1;

        IF NULLIF(LTRIM(RTRIM(@Name)), '') IS NULL
            THROW 50210, 'Supplier name required.', 1;

        IF @SupplierId IS NULL
        BEGIN

            INSERT INTO dbo.Suppliers
            (
                SupplierName,
                Address,
                ContactInfo
            )
            VALUES
            (
                @Name,
                @Address,
                @Contact
            );

        END
        ELSE
        BEGIN

            UPDATE dbo.Suppliers

            SET SupplierName = @Name,
                Address = @Address,
                ContactInfo = @Contact

            WHERE SupplierId = @SupplierId;

            IF @@ROWCOUNT <> 1
                THROW 50211, 'Supplier not found.', 1;

        END;

        COMMIT TRANSACTION;

    END TRY

    BEGIN CATCH

        IF @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;

        THROW;

    END CATCH;
END;
GO

-- =========================================
-- RECORD DELIVERY DISCREPANCY FOLLOW-UP
-- =========================================

CREATE OR ALTER PROCEDURE dbo.usp_RecordPurchaseFollowUp
    @DeliveryItemId INT,
    @ActionType NVARCHAR(30),
    @Notes NVARCHAR(255),
    @ActorId INT
AS
BEGIN
    SET NOCOUNT ON;

    BEGIN TRY
        BEGIN TRANSACTION;

        IF NOT EXISTS
        (
            SELECT 1
            FROM dbo.Employees

            WHERE EmployeeId = @ActorId
            AND IsActive = 1
            AND RoleName IN (N'Admin', N'Staff')
        )
            THROW 50200, 'Active employee required.', 1;

        IF NOT EXISTS
        (
            SELECT 1
            FROM dbo.DeliveryItems L

            INNER JOIN dbo.Deliveries D
                ON D.DeliveryId = L.DeliveryId

            WHERE L.DeliveryItemId = @DeliveryItemId
            AND D.PurchaseOrderId IS NOT NULL
            AND L.QtyRejectedOrShort > 0
        )
            THROW 50212, 'Select a delivery with a discrepancy.', 1;

        IF @ActionType IS NULL

        OR @ActionType NOT IN
        (
            N'Replacement',
            N'Adjustment',
            N'Vendor contacted',
            N'Resolved'
        )

        OR NULLIF(LTRIM(RTRIM(@Notes)), '') IS NULL

            THROW 50213, 'Action and follow-up notes required.', 1;

        INSERT INTO dbo.PurchaseFollowUps
        (
            DeliveryItemId,
            ActionType,
            Notes,
            RecordedById
        )
        VALUES
        (
            @DeliveryItemId,
            @ActionType,
            @Notes,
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

PRINT 'Remaining purchasing procedures created successfully.';
-----------------------------------
USE SolemateDB;
GO

SELECT COUNT(*) AS TotalTables
FROM sys.tables;

SELECT COUNT(*) AS TotalProcedures
FROM sys.procedures;

SELECT COUNT(*) AS TotalViews
FROM sys.views;

SELECT
    OBJECT_ID('dbo.PurchaseEstimates') AS PurchaseEstimates,
    OBJECT_ID('dbo.PurchaseFollowUps') AS PurchaseFollowUps,
    OBJECT_ID('dbo.vw_PurchasingNeeds') AS PurchasingNeeds,
    OBJECT_ID('dbo.usp_RecordPurchaseEstimate') AS RecordEstimate,
    OBJECT_ID('dbo.usp_ReviewPurchasingDraft') AS ReviewDraft;