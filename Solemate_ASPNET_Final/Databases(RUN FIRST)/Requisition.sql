USE SolemateDB;
GO

-- =============================================
-- 1. ALLOW ADMIN, MANAGER AND STAFF
-- =============================================

IF EXISTS (
    SELECT 1
    FROM sys.check_constraints
    WHERE name = 'CHK_Employees_RoleName'
    AND parent_object_id = OBJECT_ID('dbo.Employees')
)
BEGIN
    ALTER TABLE dbo.Employees
    DROP CONSTRAINT CHK_Employees_RoleName;
END;
GO

ALTER TABLE dbo.Employees
ADD CONSTRAINT CHK_Employees_RoleName
CHECK (RoleName IN ('Admin', 'Manager', 'Staff'));
GO

-- =============================================
-- 2. LOGIN ACCOUNTS
-- =============================================

IF OBJECT_ID('dbo.SolemateAccounts', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.SolemateAccounts
    (
        AccountId INT IDENTITY(1,1) PRIMARY KEY,
        EmployeeId INT NOT NULL UNIQUE,
        Username NVARCHAR(50) NOT NULL UNIQUE,
        PasswordHash NVARCHAR(255) NOT NULL,
        PasswordSalt NVARCHAR(255) NOT NULL,

        FOREIGN KEY (EmployeeId)
        REFERENCES dbo.Employees(EmployeeId)
    );
END;
GO

-- =============================================
-- 3. REQUISITION REMARKS
-- =============================================

IF COL_LENGTH('dbo.Requisitions', 'Remarks') IS NULL
BEGIN
    ALTER TABLE dbo.Requisitions
    ADD Remarks NVARCHAR(255) NULL;
END;
GO

-- =============================================
-- 4. RESTOCK REQUESTS
-- =============================================

IF OBJECT_ID('dbo.SolemateRestocks', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.SolemateRestocks
    (
        RestockId INT IDENTITY(1,1) PRIMARY KEY,
        RequisitionId INT NOT NULL UNIQUE,
        ItemId INT NOT NULL,
        QuantityNeeded INT NOT NULL,
        QuantityReceived INT NOT NULL DEFAULT 0,
        Status NVARCHAR(30) NOT NULL
            DEFAULT 'PendingRestock',

        FOREIGN KEY (RequisitionId)
        REFERENCES dbo.Requisitions(RequisitionId),

        FOREIGN KEY (ItemId)
        REFERENCES dbo.Items(ItemId),

        CHECK (QuantityNeeded >= 0),
        CHECK (QuantityReceived >= 0)
    );
END;
GO

-- =============================================
-- 5. NOTIFICATIONS
-- =============================================

IF OBJECT_ID('dbo.SolemateAlerts', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.SolemateAlerts
    (
        AlertId INT IDENTITY(1,1) PRIMARY KEY,
        EmployeeId INT NOT NULL,
        Message NVARCHAR(500) NOT NULL,
        CreatedAt DATETIME2 NOT NULL DEFAULT GETDATE(),

        FOREIGN KEY (EmployeeId)
        REFERENCES dbo.Employees(EmployeeId)
    );
END;
GO

-- =============================================
-- 6. WORKFLOW LOGS
-- =============================================

IF OBJECT_ID('dbo.SolemateWorkflowLog', 'U') IS NULL
BEGIN
    CREATE TABLE dbo.SolemateWorkflowLog
    (
        LogId INT IDENTITY(1,1) PRIMARY KEY,
        Description NVARCHAR(500) NOT NULL,
        CreatedAt DATETIME2 NOT NULL DEFAULT GETDATE()
    );
END;
GO

-- =============================================
-- 7. SAMPLE INVENTORY
-- =============================================

IF NOT EXISTS (
    SELECT 1 FROM dbo.Items
    WHERE ItemName = 'Shoes'
)
BEGIN
    INSERT INTO dbo.Items
    (ItemName, UnitOfMeasure, CurrentStockQty)
    VALUES ('Shoes', 'pairs', 20);
END;

IF NOT EXISTS (
    SELECT 1 FROM dbo.Items
    WHERE ItemName = 'Shoe Box'
)
BEGIN
    INSERT INTO dbo.Items
    (ItemName, UnitOfMeasure, CurrentStockQty)
    VALUES ('Shoe Box', 'pcs', 5);
END;

IF NOT EXISTS (
    SELECT 1 FROM dbo.Items
    WHERE ItemName = 'Shoelaces'
)
BEGIN
    INSERT INTO dbo.Items
    (ItemName, UnitOfMeasure, CurrentStockQty)
    VALUES ('Shoelaces', 'pairs', 0);
END;

IF NOT EXISTS (
    SELECT 1 FROM dbo.Items
    WHERE ItemName = 'Cleaning Kit'
)
BEGIN
    INSERT INTO dbo.Items
    (ItemName, UnitOfMeasure, CurrentStockQty)
    VALUES ('Cleaning Kit', 'sets', 10);
END;
GO

PRINT 'Solemate database setup completed.';