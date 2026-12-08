USE SolemateDB;
GO

-- 1. Align Employees role constraint to Admin and Staff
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

UPDATE dbo.Employees
SET RoleName = N'Staff'
WHERE RoleName NOT IN (N'Admin', N'Staff');
GO

ALTER TABLE dbo.Employees
ADD CONSTRAINT CHK_Employees_RoleName
    CHECK (RoleName IN (N'Admin', N'Staff'));
GO

-- 2. Give seeded items realistic restock thresholds so low-stock alerts trigger properly
UPDATE dbo.Items SET RestockThreshold = 8  WHERE ItemName = N'Shoes'        AND RestockThreshold = 0;
UPDATE dbo.Items SET RestockThreshold = 10 WHERE ItemName = N'Shoe Box'     AND RestockThreshold = 0;
UPDATE dbo.Items SET RestockThreshold = 10 WHERE ItemName = N'Shoelaces'    AND RestockThreshold = 0;
UPDATE dbo.Items SET RestockThreshold = 5  WHERE ItemName = N'Cleaning Kit' AND RestockThreshold = 0;
GO

-- 3. Ensure Notifications table has IsRead & CreatedAt consistency and helper insert proc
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
        IsRead BIT NOT NULL DEFAULT 0,
        CreatedAt DATETIME2 NOT NULL DEFAULT GETDATE(),
        CONSTRAINT FK_Notifications_Item FOREIGN KEY (ItemId) REFERENCES dbo.Items(ItemId),
        CONSTRAINT FK_Notifications_Employee FOREIGN KEY (PerformedById) REFERENCES dbo.Employees(EmployeeId)
    );
END;
GO

-- 4. Create / Update Employee + Account procedure (Admin only)
CREATE OR ALTER PROCEDURE dbo.usp_SaveEmployeeAccount
    @ActorId INT,
    @EmployeeId INT = NULL,
    @FullName NVARCHAR(120),
    @RoleName NVARCHAR(20),
    @IsActive BIT,
    @Username NVARCHAR(50) = NULL,
    @PasswordHash NVARCHAR(255) = NULL,
    @PasswordSalt NVARCHAR(255) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    BEGIN TRY
        BEGIN TRANSACTION;

        IF NOT EXISTS (
            SELECT 1 FROM dbo.Employees
            WHERE EmployeeId = @ActorId AND IsActive = 1 AND RoleName = N'Admin'
        )
            THROW 50300, 'Only an active Admin can manage employee accounts.', 1;

        IF NULLIF(LTRIM(RTRIM(@FullName)), N'') IS NULL
            THROW 50301, 'Employee full name is required.', 1;

        IF @RoleName NOT IN (N'Admin', N'Staff')
            THROW 50302, 'Role must be Admin or Staff.', 1;

        DECLARE @TargetEmpId INT = @EmployeeId;

        IF @TargetEmpId IS NULL
        BEGIN
            INSERT INTO dbo.Employees (FullName, RoleName, IsActive)
            VALUES (LTRIM(RTRIM(@FullName)), @RoleName, @IsActive);

            SET @TargetEmpId = CONVERT(INT, SCOPE_IDENTITY());
        END
        ELSE
        BEGIN
            UPDATE dbo.Employees
            SET FullName = LTRIM(RTRIM(@FullName)),
                RoleName = @RoleName,
                IsActive = @IsActive
            WHERE EmployeeId = @TargetEmpId;

            IF @@ROWCOUNT <> 1
                THROW 50303, 'Employee not found.', 1;
        END;

        IF NULLIF(LTRIM(RTRIM(@Username)), N'') IS NOT NULL
        BEGIN
            IF EXISTS (
                SELECT 1 FROM dbo.SolemateAccounts
                WHERE Username = LTRIM(RTRIM(@Username))
                  AND EmployeeId <> @TargetEmpId
            )
                THROW 50304, 'Username is already in use.', 1;

            IF EXISTS (SELECT 1 FROM dbo.SolemateAccounts WHERE EmployeeId = @TargetEmpId)
            BEGIN
                UPDATE dbo.SolemateAccounts
                SET Username = LTRIM(RTRIM(@Username)),
                    PasswordHash = COALESCE(NULLIF(@PasswordHash, N''), PasswordHash),
                    PasswordSalt = COALESCE(NULLIF(@PasswordSalt, N''), PasswordSalt)
                WHERE EmployeeId = @TargetEmpId;
            END
            ELSE
            BEGIN
                IF NULLIF(@PasswordHash, N'') IS NULL OR NULLIF(@PasswordSalt, N'') IS NULL
                    THROW 50305, 'Password is required when creating a new login account.', 1;

                INSERT INTO dbo.SolemateAccounts (EmployeeId, Username, PasswordHash, PasswordSalt)
                VALUES (@TargetEmpId, LTRIM(RTRIM(@Username)), @PasswordHash, @PasswordSalt);
            END;
        END;

        INSERT INTO dbo.SolemateWorkflowLog (Description)
        VALUES (CONCAT(N'Admin #', @ActorId, N' saved employee/account for ', @FullName, N' (', @RoleName, N').'));

        COMMIT TRANSACTION;
        SELECT @TargetEmpId AS SavedEmployeeId;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

-- 5. Release stock for an Approved Requisition (Admin or Staff)
CREATE OR ALTER PROCEDURE dbo.usp_FulfillRequisitionStock
    @RequisitionId INT,
    @ActorId INT
AS
BEGIN
    SET NOCOUNT ON;
    BEGIN TRY
        BEGIN TRANSACTION;

        IF NOT EXISTS (
            SELECT 1 FROM dbo.Employees
            WHERE EmployeeId = @ActorId AND IsActive = 1 AND RoleName IN (N'Admin', N'Staff')
        )
            THROW 50310, 'Active Admin or Staff required.', 1;

        DECLARE @ReqNum NVARCHAR(40);
        DECLARE @ApprovalStatus NVARCHAR(30);

        SELECT @ReqNum = RequisitionNumber, @ApprovalStatus = ApprovalStatus
        FROM dbo.Requisitions WITH (UPDLOCK, HOLDLOCK)
        WHERE RequisitionId = @RequisitionId;

        IF @ReqNum IS NULL
            THROW 50311, 'Requisition not found.', 1;

        IF @ApprovalStatus <> N'Approved'
            THROW 50312, 'Requisition must be Approved before stock release.', 1;

        DECLARE @ItemId INT, @ReqItemId INT, @Remaining INT, @Stock INT, @Threshold INT;

        DECLARE cur CURSOR LOCAL FAST_FORWARD FOR
            SELECT RI.RequisitionItemId, RI.ItemId, (RI.QtyRequested - RI.QtyReleased), I.CurrentStockQty, I.RestockThreshold
            FROM dbo.RequisitionItems RI
            INNER JOIN dbo.Items I ON I.ItemId = RI.ItemId
            WHERE RI.RequisitionId = @RequisitionId
              AND (RI.QtyRequested - RI.QtyReleased) > 0;

        OPEN cur;
        FETCH NEXT FROM cur INTO @ReqItemId, @ItemId, @Remaining, @Stock, @Threshold;

        WHILE @@FETCH_STATUS = 0
        BEGIN
            DECLARE @CanRelease INT = CASE WHEN @Stock >= @Remaining THEN @Remaining
                                         WHEN @Stock > 0 THEN @Stock
                                         ELSE 0 END;

            DECLARE @Shortage INT = @Remaining - @CanRelease;

            IF @CanRelease > 0
            BEGIN
                SET @Stock = @Stock - @CanRelease;
                UPDATE dbo.Items SET CurrentStockQty = @Stock WHERE ItemId = @ItemId;

                UPDATE dbo.RequisitionItems
                SET QtyReleased = QtyReleased + @CanRelease,
                    StockAvailableFlag = CASE WHEN @Shortage = 0 THEN 1 ELSE 0 END
                WHERE RequisitionItemId = @ReqItemId;

                INSERT INTO dbo.InventoryTransactions (
                    TransactionType, ItemId, QtyChange, ReferenceNumber, PerformedById, TriggeredRestockFlag
                )
                VALUES (
                    N'Releasing', @ItemId, -@CanRelease, @ReqNum, @ActorId,
                    CASE WHEN @Stock <= @Threshold THEN 1 ELSE 0 END
                );
            END
            ELSE
            BEGIN
                UPDATE dbo.RequisitionItems SET StockAvailableFlag = 0 WHERE RequisitionItemId = @ReqItemId;
            END;

            IF @Shortage > 0
            BEGIN
                IF NOT EXISTS (SELECT 1 FROM dbo.SolemateRestocks WHERE RequisitionId = @RequisitionId AND ItemId = @ItemId)
                BEGIN
                    INSERT INTO dbo.SolemateRestocks (RequisitionId, ItemId, QuantityNeeded, QuantityReceived, Status)
                    VALUES (@RequisitionId, @ItemId, @Shortage, 0, N'PendingRestock');
                END;

                INSERT INTO dbo.Notifications (Title, Message, Category, ReferenceNumber, ItemId, PerformedById)
                VALUES (
                    N'Requisition Shortage - Restock Initiated',
                    CONCAT(N'Requisition ', @ReqNum, N' short by ', @Shortage, N' unit(s); restock queued.'),
                    N'ShortageHold',
                    @ReqNum,
                    @ItemId,
                    @ActorId
                );
            END;

            IF @Stock <= @Threshold
            BEGIN
                INSERT INTO dbo.Notifications (Title, Message, Category, ReferenceNumber, ItemId, PerformedById)
                VALUES (
                    N'Low Stock Alert',
                    CONCAT(N'Item #', @ItemId, N' is at ', @Stock, N' (Threshold: ', @Threshold, N').'),
                    N'LowStock',
                    @ReqNum,
                    @ItemId,
                    @ActorId
                );
            END;

            FETCH NEXT FROM cur INTO @ReqItemId, @ItemId, @Remaining, @Stock, @Threshold;
        END;

        CLOSE cur;
        DEALLOCATE cur;

        UPDATE dbo.Requisitions
        SET FulfillmentStatus = CASE
            WHEN NOT EXISTS (
                SELECT 1 FROM dbo.RequisitionItems
                WHERE RequisitionId = @RequisitionId AND QtyReleased < QtyRequested
            ) THEN N'Completed'
            WHEN EXISTS (
                SELECT 1 FROM dbo.RequisitionItems WHERE RequisitionId = @RequisitionId AND QtyReleased > 0
            ) THEN N'PartiallyReleased'
            ELSE N'PendingRestock'
        END
        WHERE RequisitionId = @RequisitionId;

        INSERT INTO dbo.SolemateWorkflowLog (Description)
        VALUES (CONCAT(N'Processed stock release/restock check for Requisition ', @ReqNum, N'.'));

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF CURSOR_STATUS('local', 'cur') >= 0
        BEGIN
            CLOSE cur;
            DEALLOCATE cur;
        END;
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

-- 6. Create Delivery Header (Admin or Staff)
CREATE OR ALTER PROCEDURE dbo.usp_CreateDeliveryHeader
    @ReceivingNumber NVARCHAR(40),
    @DeliverySourceType NVARCHAR(30),
    @PurchaseOrderId INT = NULL,
    @RequisitionId INT = NULL,
    @SupplierId INT = NULL,
    @ReceivedById INT,
    @DateReceived DATE
AS
BEGIN
    SET NOCOUNT ON;
    BEGIN TRY
        BEGIN TRANSACTION;

        IF NOT EXISTS (
            SELECT 1 FROM dbo.Employees
            WHERE EmployeeId = @ReceivedById AND IsActive = 1 AND RoleName IN (N'Admin', N'Staff')
        )
            THROW 50320, 'Active Admin or Staff required.', 1;

        IF @DeliverySourceType NOT IN (N'Supplier', N'Branch', N'Internal')
            THROW 50321, 'Invalid DeliverySourceType. Use Supplier, Branch, or Internal.', 1;

        INSERT INTO dbo.Deliveries (
            ReceivingNumber, DeliverySourceType, PurchaseOrderId, RequisitionId,
            SupplierId, ReceivedById, DateReceived, ShipmentStatus
        )
        VALUES (
            @ReceivingNumber, @DeliverySourceType, @PurchaseOrderId, @RequisitionId,
            @SupplierId, @ReceivedById, @DateReceived, N'In Transit'
        );

        DECLARE @NewId INT = CONVERT(INT, SCOPE_IDENTITY());

        INSERT INTO dbo.SolemateWorkflowLog (Description)
        VALUES (CONCAT(N'Logged delivery ', @ReceivingNumber, N' (', @DeliverySourceType, N') as In Transit.'));

        COMMIT TRANSACTION;
        SELECT @NewId AS CreatedDeliveryId;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO