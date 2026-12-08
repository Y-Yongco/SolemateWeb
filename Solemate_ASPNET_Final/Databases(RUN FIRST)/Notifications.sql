USE SolemateDB;
GO

-- =============================================
-- 8. IN-APP NOTIFICATIONS
-- =============================================
IF OBJECT_ID(N'dbo.Notifications', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.Notifications (
        NotificationId INT IDENTITY(1,1) PRIMARY KEY,
        Title NVARCHAR(140) NOT NULL,
        Message NVARCHAR(500) NOT NULL,
        Category NVARCHAR(40) NOT NULL, -- LowStock, ShortageHold, StockIn, StockOut, ReorderApproved
        ReferenceNumber NVARCHAR(60) NULL,
        ItemId INT NULL,
        PerformedById INT NULL,
        IsRead BIT NOT NULL DEFAULT 0,
        CreatedAt DATETIME2 NOT NULL DEFAULT GETDATE(),
        CONSTRAINT FK_Notifications_Item FOREIGN KEY (ItemId) REFERENCES dbo.Items(ItemId),
        CONSTRAINT FK_Notifications_Employee FOREIGN KEY (PerformedById) REFERENCES dbo.Employees(EmployeeId)
    );

    CREATE INDEX IX_Notifications_IsRead_CreatedAt
        ON dbo.Notifications (IsRead, CreatedAt DESC);
END;
GO