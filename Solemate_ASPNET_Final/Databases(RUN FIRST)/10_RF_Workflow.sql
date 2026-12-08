USE SolemateDB;
GO
SET XACT_ABORT ON;
IF OBJECT_ID(N'dbo.usp_LockSharedWorkflow',N'P') IS NULL OR COL_LENGTH(N'dbo.SolemateAccounts',N'IsLocked') IS NULL
 THROW 52000,'Install scripts 01-08 before RF workflow.',1;
IF OBJECT_ID(N'dbo.RfDocuments',N'U') IS NULL AND (EXISTS(SELECT 1 FROM dbo.Requisitions WHERE RequisitionNumber LIKE 'RF2-%') OR EXISTS(SELECT 1 FROM dbo.PurchaseOrders WHERE PoNumber LIKE 'PO2-%') OR EXISTS(SELECT 1 FROM dbo.Deliveries WHERE ReceivingNumber LIKE 'RCV2-%' OR ReceivingNumber LIKE 'DLV2-%') OR EXISTS(SELECT 1 FROM dbo.InventoryTransactions WHERE ReferenceNumber LIKE 'RF2-%' OR ReferenceNumber LIKE 'PO2-%' OR ReferenceNumber LIKE 'DLV2-%' OR ReferenceNumber LIKE 'RCV2-%'))
 THROW 52021,'Existing legacy document uses a reserved RF2/PO2/DLV2/RCV2 prefix. Review it before migrating.',1;
BEGIN TRANSACTION;
IF OBJECT_ID(N'dbo.RfDocuments',N'U') IS NULL
BEGIN
 CREATE TABLE dbo.RfDocuments(
  RfId int IDENTITY PRIMARY KEY, RfNumber AS (CONVERT(varchar(40),'RF2-'+CONVERT(varchar(20),RfId))) PERSISTED,
  RequesterId int NOT NULL REFERENCES dbo.Employees(EmployeeId), Reason nvarchar(255) NOT NULL,
  RequestKind varchar(16) NOT NULL DEFAULT 'Purchase' CHECK(RequestKind IN ('Purchase','StockIssue','Replenishment')),
  Status varchar(24) NOT NULL CHECK(Status IN ('Draft','Submitted','Returned','Approved','Cancelled','Ordered','PartiallyReceived','Received','Fulfilled','ReceivedPendingIssue')),
  Version int NOT NULL DEFAULT 1, CreatedAt datetime2 NOT NULL DEFAULT SYSUTCDATETIME(), UpdatedAt datetime2 NOT NULL DEFAULT SYSUTCDATETIME(),
  ApprovedById int NULL REFERENCES dbo.Employees(EmployeeId), ApprovedAt datetime2 NULL,
  CONSTRAINT CK_Rf_Approval CHECK(ApprovedById IS NULL OR ApprovedById<>RequesterId));
 CREATE TABLE dbo.RfLines(RfId int NOT NULL REFERENCES dbo.RfDocuments(RfId), ItemId int NOT NULL REFERENCES dbo.Items(ItemId),
  Quantity int NOT NULL CHECK(Quantity>0), QtyReleased int NOT NULL DEFAULT 0, PRIMARY KEY(RfId,ItemId), CHECK(QtyReleased>=0 AND QtyReleased<=Quantity));
 CREATE TABLE dbo.RfPurchaseOrders(PoId int IDENTITY PRIMARY KEY, PoNumber AS (CONVERT(varchar(40),'PO2-'+CONVERT(varchar(20),PoId))) PERSISTED,
  RfId int NOT NULL UNIQUE REFERENCES dbo.RfDocuments(RfId), SupplierId int NOT NULL REFERENCES dbo.Suppliers(SupplierId),
  CreatedById int NOT NULL REFERENCES dbo.Employees(EmployeeId), CreatedAt datetime2 NOT NULL DEFAULT SYSUTCDATETIME(),
  Status varchar(24) NOT NULL CHECK(Status IN ('Ordered','InTransit','PartiallyReceived','Received')), Version int NOT NULL DEFAULT 1);
 CREATE TABLE dbo.RfPurchaseLines(PoId int NOT NULL REFERENCES dbo.RfPurchaseOrders(PoId), ItemId int NOT NULL REFERENCES dbo.Items(ItemId),
  QtyOrdered int NOT NULL CHECK(QtyOrdered>0), UnitCost decimal(12,2) NOT NULL CHECK(UnitCost>=0),
  QtyReceived int NOT NULL DEFAULT 0 CHECK(QtyReceived>=0), PRIMARY KEY(PoId,ItemId));
 CREATE TABLE dbo.RfReceipts(ReceiptId int IDENTITY PRIMARY KEY,
  DeliveryNumber AS (CONVERT(varchar(40),'DLV2-'+CONVERT(varchar(20),ReceiptId))) PERSISTED,
  ReceiptNumber AS (CONVERT(varchar(40),'RCV2-'+CONVERT(varchar(20),ReceiptId))) PERSISTED,
  PoId int NOT NULL REFERENCES dbo.RfPurchaseOrders(PoId), ReceivedById int NOT NULL REFERENCES dbo.Employees(EmployeeId),
  ReceivedAt datetime2 NOT NULL DEFAULT SYSUTCDATETIME(), SubmissionToken uniqueidentifier NOT NULL UNIQUE);
 CREATE TABLE dbo.RfReceiptLines(ReceiptId int NOT NULL REFERENCES dbo.RfReceipts(ReceiptId), ItemId int NOT NULL REFERENCES dbo.Items(ItemId),
  QtyAccepted int NOT NULL CHECK(QtyAccepted>=0), QtyRejected int NOT NULL CHECK(QtyRejected>=0),
  VarianceReason nvarchar(255) NULL, PRIMARY KEY(ReceiptId,ItemId), CHECK(QtyAccepted>0 OR QtyRejected>0));
 CREATE TABLE dbo.RfAudit(AuditId bigint IDENTITY PRIMARY KEY, RfId int NOT NULL REFERENCES dbo.RfDocuments(RfId),
  ActorId int NOT NULL REFERENCES dbo.Employees(EmployeeId), Action varchar(24) NOT NULL, AtUtc datetime2 NOT NULL DEFAULT SYSUTCDATETIME(),
  Notes nvarchar(255) NULL, BeforeData xml NULL, AfterData xml NULL);
 CREATE INDEX IX_RfAudit_Rf ON dbo.RfAudit(RfId,AuditId);
 CREATE INDEX IX_RfReceipts_Po ON dbo.RfReceipts(PoId,ReceiptId);
END;
COMMIT;
GO
CREATE OR ALTER PROCEDURE dbo.usp_RfActor @ActorId int, @AdminOnly bit=0
AS
BEGIN
 SET NOCOUNT ON;
 IF NOT EXISTS(SELECT 1 FROM dbo.Employees e JOIN dbo.SolemateAccounts a ON a.EmployeeId=e.EmployeeId
 WHERE e.EmployeeId=@ActorId AND e.IsActive=1 AND a.IsLocked=0 AND (e.RoleName='Admin' OR (e.RoleName='Staff' AND @AdminOnly=0)))
 THROW 52001,'Active authorized account required.',1;
END;
GO
CREATE OR ALTER PROCEDURE dbo.usp_RfAudit @RfId int,@ActorId int,@Action varchar(24),@Notes nvarchar(255)=NULL,@Before xml=NULL
AS
BEGIN
 SET NOCOUNT ON;
 DECLARE @After xml=(SELECT d.RfNumber,d.RequesterId,d.Reason,d.RequestKind,d.Status,d.Version,d.ApprovedById,d.ApprovedAt,
 (SELECT l.ItemId,l.Quantity,l.QtyReleased FROM dbo.RfLines l WHERE l.RfId=d.RfId ORDER BY l.ItemId FOR XML PATH('Line'),TYPE) AS Lines,
 (SELECT p.PoNumber,p.SupplierId,p.Status,p.CreatedById,p.Version,
 (SELECT pl.ItemId,pl.QtyOrdered,pl.UnitCost,pl.QtyReceived FROM dbo.RfPurchaseLines pl WHERE pl.PoId=p.PoId FOR XML PATH('Line'),TYPE) AS Lines,
 (SELECT r.ReceiptNumber,r.DeliveryNumber,r.ReceivedById,r.ReceivedAt,
 (SELECT rl.ItemId,rl.QtyAccepted,rl.QtyRejected,rl.VarianceReason FROM dbo.RfReceiptLines rl WHERE rl.ReceiptId=r.ReceiptId FOR XML PATH('Line'),TYPE) AS Lines
 FROM dbo.RfReceipts r WHERE r.PoId=p.PoId FOR XML PATH('Receipt'),TYPE) AS Receipts
 FROM dbo.RfPurchaseOrders p WHERE p.RfId=d.RfId FOR XML PATH('PO'),TYPE) AS PurchaseOrder
 FROM dbo.RfDocuments d WHERE d.RfId=@RfId FOR XML PATH('RF'),TYPE);
 INSERT dbo.RfAudit(RfId,ActorId,Action,Notes,BeforeData,AfterData) VALUES(@RfId,@ActorId,@Action,@Notes,@Before,@After);
 INSERT dbo.SolemateWorkflowLog(ModuleName,PerformedById,Description)
 SELECT 'RF',@ActorId,CONCAT(RfNumber,' ',@Action,': ',COALESCE(@Notes,'')) FROM dbo.RfDocuments WHERE RfId=@RfId;
 IF @Action IN ('CreatedSubmitted','Submitted','Resubmitted')
  INSERT dbo.Notifications(Title,Message,Category,ReferenceNumber,PerformedById,TargetRole)
  SELECT 'RF awaiting review',CONCAT(RfNumber,' submitted for approval.'),'RequisitionReview',RfNumber,@ActorId,'Admin' FROM dbo.RfDocuments WHERE RfId=@RfId;
 IF @Action IN ('Return','Approve','Cancel','POCreated','ReceiptPosted')
  INSERT dbo.SolemateAlerts(EmployeeId,Message) SELECT RequesterId,CONCAT(RfNumber,' ',@Action,': ',COALESCE(@Notes,'')) FROM dbo.RfDocuments WHERE RfId=@RfId;
END;
GO
-- XML is passed as a parameter; all lines are replaced atomically with version checking.
CREATE OR ALTER PROCEDURE dbo.usp_RfSave @ActorId int,@RfId int,@Version int,@Reason nvarchar(255),@Lines nvarchar(max),@Submit bit,@Kind varchar(16)='Purchase'
AS
BEGIN
 SET NOCOUNT ON; SET XACT_ABORT ON;
 BEGIN TRY
 BEGIN TRAN; EXEC dbo.usp_LockSharedWorkflow; EXEC dbo.usp_RfActor @ActorId;
 DECLARE @x xml=TRY_CONVERT(xml,@Lines), @Role varchar(20)=(SELECT RoleName FROM dbo.Employees WHERE EmployeeId=@ActorId),@Status varchar(24),@Owner int,@Before xml,@Action varchar(24);
 IF @x IS NULL OR @x.exist('/Lines/Line')=0 OR NULLIF(LTRIM(RTRIM(@Reason)),'') IS NULL THROW 52002,'Reason and at least one product are required.',1;
 DECLARE @L TABLE(ItemId int PRIMARY KEY,Quantity int NOT NULL CHECK(Quantity>0));
 INSERT @L SELECT n.value('@ItemId','int'),n.value('@Quantity','int') FROM @x.nodes('/Lines/Line') t(n);
 IF EXISTS(SELECT 1 FROM @L l LEFT JOIN dbo.Items i ON i.ItemId=l.ItemId WHERE i.ItemId IS NULL) THROW 52003,'Unknown inventory item.',1;
 IF @RfId=0
 BEGIN
  IF @Kind IS NULL OR @Kind NOT IN ('Purchase','StockIssue','Replenishment') THROW 52002,'Invalid RF type.',1;
  INSERT dbo.RfDocuments(RequesterId,Reason,Status,RequestKind) VALUES(@ActorId,@Reason,CASE WHEN @Submit=1 THEN 'Submitted' ELSE 'Draft' END,@Kind);
  SET @RfId=CONVERT(int,SCOPE_IDENTITY()); SET @Action=CASE WHEN @Submit=1 THEN 'CreatedSubmitted' ELSE 'CreatedDraft' END;
 END
 ELSE
 BEGIN
  SELECT @Status=Status,@Owner=RequesterId FROM dbo.RfDocuments WHERE RfId=@RfId AND Version=@Version;
  IF @Status IS NULL THROW 52004,'RF changed or does not exist. Reload.',1;
  IF @Owner<>@ActorId AND (@Role<>'Admin' OR @Status<>'Submitted') THROW 52001,'Only the owner, or an Admin editing a submitted RF, can edit this document.',1;
  IF @Status NOT IN ('Draft','Submitted','Returned') THROW 52005,'RF is locked.',1;
  IF @Status='Returned' AND @Submit=1 AND @Owner<>@ActorId THROW 52006,'Only the requester can resubmit a returned RF.',1;
  IF @Status='Draft' AND @Submit=1 AND @Owner<>@ActorId THROW 52006,'Only the requester can submit a draft.',1;
  SELECT TOP(1) @Before=AfterData FROM dbo.RfAudit WHERE RfId=@RfId ORDER BY AuditId DESC;
  SET @Action=CASE WHEN @Submit=1 AND @Status='Returned' THEN 'Resubmitted' WHEN @Submit=1 AND @Status='Draft' THEN 'Submitted' ELSE 'Edited' END;
  UPDATE dbo.RfDocuments SET Reason=@Reason,Status=CASE WHEN @Submit=1 THEN 'Submitted' ELSE Status END,Version=Version+1,UpdatedAt=SYSUTCDATETIME() WHERE RfId=@RfId;
  DELETE dbo.RfLines WHERE RfId=@RfId;
 END;
 INSERT dbo.RfLines(RfId,ItemId,Quantity) SELECT @RfId,ItemId,Quantity FROM @L;
 EXEC dbo.usp_RfAudit @RfId,@ActorId,@Action,NULL,@Before;
 COMMIT; SELECT @RfId AS Id;
 END TRY BEGIN CATCH IF XACT_STATE()<>0 ROLLBACK; THROW; END CATCH;
END;
GO
-- Stock-issue RFs release available stock, and order only the remaining quantity.
-- Legacy holds retain priority. All calls share the same transaction-scoped workflow lock.
CREATE OR ALTER PROCEDURE dbo.usp_RfReconcileIssues @ItemId int,@ActorId int
AS
BEGIN
 SET NOCOUNT ON; EXEC dbo.usp_LockSharedWorkflow;
 DECLARE @Stock int,@Id int,@Due int,@Take int,@Ref varchar(40),@Before xml,@Note nvarchar(255);
 SELECT @Stock=CurrentStockQty FROM dbo.Items WITH(UPDLOCK,HOLDLOCK) WHERE ItemId=@ItemId;
 IF @Stock IS NULL OR @Stock<0 THROW 52017,'Invalid inventory stock.',1;
 -- Do not consume stock reserved against earlier legacy holds that cannot yet be fully released.
 DECLARE @LegacyDue bigint=(SELECT COALESCE(SUM(CONVERT(bigint,l.QtyRequested)-l.QtyReleased),0) FROM dbo.RequisitionItems l JOIN dbo.Requisitions q ON q.RequisitionId=l.RequisitionId WHERE l.ItemId=@ItemId AND q.ApprovalStatus='Approved' AND q.FulfillmentStatus IN ('Open','PendingRestock','PartiallyReleased') AND l.QtyRequested>l.QtyReleased);
 SET @Stock=CASE WHEN @LegacyDue>=@Stock THEN 0 ELSE @Stock-CONVERT(int,@LegacyDue) END;
 DECLARE pending_issues CURSOR LOCAL STATIC READ_ONLY FOR
 SELECT d.RfId,l.Quantity-l.QtyReleased,d.RfNumber FROM dbo.RfDocuments d JOIN dbo.RfLines l ON l.RfId=d.RfId
 WHERE l.ItemId=@ItemId AND d.RequestKind='StockIssue' AND d.Status IN ('Approved','Ordered','PartiallyReceived','ReceivedPendingIssue') AND l.Quantity>l.QtyReleased ORDER BY d.RfId;
 OPEN pending_issues; FETCH NEXT FROM pending_issues INTO @Id,@Due,@Ref;
 WHILE @@FETCH_STATUS=0 AND @Stock>0
 BEGIN
  SET @Take=CASE WHEN @Stock<@Due THEN @Stock ELSE @Due END;
  SELECT TOP(1) @Before=AfterData FROM dbo.RfAudit WHERE RfId=@Id ORDER BY AuditId DESC;
  UPDATE dbo.Items SET CurrentStockQty=CurrentStockQty-@Take WHERE ItemId=@ItemId;
  SET @Stock=@Stock-@Take;
  UPDATE dbo.RfLines SET QtyReleased=QtyReleased+@Take WHERE RfId=@Id AND ItemId=@ItemId;
  UPDATE dbo.RfDocuments SET Version=Version+1,UpdatedAt=SYSUTCDATETIME(),Status=CASE
   WHEN Status='Approved' AND NOT EXISTS(SELECT 1 FROM dbo.RfLines WHERE RfId=@Id AND Quantity>QtyReleased) THEN 'Fulfilled'
   WHEN Status='ReceivedPendingIssue' AND NOT EXISTS(SELECT 1 FROM dbo.RfLines WHERE RfId=@Id AND Quantity>QtyReleased) THEN 'Received' ELSE Status END WHERE RfId=@Id;
  INSERT dbo.InventoryTransactions(TransactionType,ItemId,QtyChange,ReferenceNumber,PerformedById,TriggeredRestockFlag)
  SELECT 'Releasing',ItemId,-@Take,@Ref,@ActorId,CASE WHEN CurrentStockQty<=RestockThreshold THEN 1 ELSE 0 END FROM dbo.Items WHERE ItemId=@ItemId;
  SET @Note=CONCAT('Released ',@Take,' units of item ',@ItemId,' from inventory.');
  EXEC dbo.usp_RfAudit @Id,@ActorId,'StockReleased',@Note,@Before;
  FETCH NEXT FROM pending_issues INTO @Id,@Due,@Ref;
 END;
 CLOSE pending_issues; DEALLOCATE pending_issues;
END;
GO
CREATE OR ALTER PROCEDURE dbo.usp_RfTransition @ActorId int,@RfId int,@Version int,@Action varchar(24),@Notes nvarchar(255)=NULL
AS
BEGIN
 SET NOCOUNT ON; SET XACT_ABORT ON;
 BEGIN TRY
 BEGIN TRAN; EXEC dbo.usp_LockSharedWorkflow; EXEC dbo.usp_RfActor @ActorId;
 DECLARE @Status varchar(24),@Owner int,@Before xml,@New varchar(24),@Role varchar(20)=(SELECT RoleName FROM dbo.Employees WHERE EmployeeId=@ActorId);
 SELECT @Status=Status,@Owner=RequesterId FROM dbo.RfDocuments WHERE RfId=@RfId AND Version=@Version;
 IF @Status IS NULL THROW 52004,'RF changed or does not exist. Reload.',1;
 IF @Action='Approve' AND @Role='Admin' AND @Status='Submitted'
 BEGIN
  IF @Owner=@ActorId THROW 52007,'A different Admin must approve an Admin-created RF.',1;
  SET @New='Approved';
 END
 ELSE IF @Action='Return' AND @Role='Admin' AND @Status='Submitted' AND NULLIF(LTRIM(RTRIM(@Notes)),'') IS NOT NULL SET @New='Returned';
 ELSE IF @Action='Cancel' AND @Owner=@ActorId AND @Status IN ('Draft','Submitted','Returned') SET @New='Cancelled';
 ELSE THROW 52008,'Action not permitted for this RF status or role. Return requires a reason.',1;
 SELECT TOP(1) @Before=AfterData FROM dbo.RfAudit WHERE RfId=@RfId ORDER BY AuditId DESC;
 UPDATE dbo.RfDocuments SET Status=@New,Version=Version+1,UpdatedAt=SYSUTCDATETIME(),
 ApprovedById=CASE WHEN @New='Approved' THEN @ActorId ELSE ApprovedById END,
 ApprovedAt=CASE WHEN @New='Approved' THEN SYSUTCDATETIME() ELSE ApprovedAt END WHERE RfId=@RfId;
 EXEC dbo.usp_RfAudit @RfId,@ActorId,@Action,@Notes,@Before;
 IF @New='Approved' AND EXISTS(SELECT 1 FROM dbo.RfDocuments WHERE RfId=@RfId AND RequestKind='StockIssue')
 BEGIN
  DECLARE @ItemId int;
  DECLARE approve_items CURSOR LOCAL STATIC READ_ONLY FOR SELECT ItemId FROM dbo.RfLines WHERE RfId=@RfId ORDER BY ItemId;
  OPEN approve_items; FETCH NEXT FROM approve_items INTO @ItemId;
  WHILE @@FETCH_STATUS=0 BEGIN EXEC dbo.usp_ReconcileItemRestocks @ItemId,@ActorId; EXEC dbo.usp_RfReconcileIssues @ItemId,@ActorId; FETCH NEXT FROM approve_items INTO @ItemId; END;
  CLOSE approve_items; DEALLOCATE approve_items;
 END;
 COMMIT;
 END TRY BEGIN CATCH IF XACT_STATE()<>0 ROLLBACK; THROW; END CATCH;
END;
GO
CREATE OR ALTER PROCEDURE dbo.usp_RfCreatePo @ActorId int,@RfId int,@Version int,@SupplierId int,@Costs nvarchar(max)
AS
BEGIN
 SET NOCOUNT ON; SET XACT_ABORT ON;
 BEGIN TRY
 BEGIN TRAN; EXEC dbo.usp_LockSharedWorkflow; EXEC dbo.usp_RfActor @ActorId,1;
 IF NOT EXISTS(SELECT 1 FROM dbo.RfDocuments WHERE RfId=@RfId AND Version=@Version AND Status='Approved') THROW 52009,'RF must be approved and unchanged.',1;
 IF NOT EXISTS(SELECT 1 FROM dbo.Suppliers WHERE SupplierId=@SupplierId) THROW 52010,'Select an existing supplier.',1;
 DECLARE @x xml=TRY_CONVERT(xml,@Costs),@PoId int,@Before xml;
 IF @x IS NULL OR @x.exist('/Lines/Line')=0 THROW 52011,'At least one order line and cost is required.',1;
 DECLARE @C TABLE(ItemId int PRIMARY KEY,UnitCost decimal(12,2) NOT NULL CHECK(UnitCost>=0));
 INSERT @C SELECT n.value('@ItemId','int'),n.value('@UnitCost','decimal(12,2)') FROM @x.nodes('/Lines/Line') t(n);
 IF EXISTS(SELECT ItemId FROM dbo.RfLines WHERE RfId=@RfId AND Quantity>QtyReleased EXCEPT SELECT ItemId FROM @C) OR EXISTS(SELECT ItemId FROM @C EXCEPT SELECT ItemId FROM dbo.RfLines WHERE RfId=@RfId AND Quantity>QtyReleased) THROW 52011,'Costs must match every approved RF line.',1;
 SELECT TOP(1) @Before=AfterData FROM dbo.RfAudit WHERE RfId=@RfId ORDER BY AuditId DESC;
 INSERT dbo.RfPurchaseOrders(RfId,SupplierId,CreatedById,Status) VALUES(@RfId,@SupplierId,@ActorId,'Ordered'); SET @PoId=CONVERT(int,SCOPE_IDENTITY());
 INSERT dbo.RfPurchaseLines(PoId,ItemId,QtyOrdered,UnitCost) SELECT @PoId,l.ItemId,l.Quantity-l.QtyReleased,c.UnitCost FROM dbo.RfLines l JOIN @C c ON l.ItemId=c.ItemId WHERE l.RfId=@RfId AND l.Quantity>l.QtyReleased;
 UPDATE dbo.RfDocuments SET Status='Ordered',Version=Version+1,UpdatedAt=SYSUTCDATETIME() WHERE RfId=@RfId;
 EXEC dbo.usp_RfAudit @RfId,@ActorId,'POCreated',NULL,@Before;
 COMMIT; SELECT @PoId AS Id;
 END TRY BEGIN CATCH IF XACT_STATE()<>0 ROLLBACK; THROW; END CATCH;
END;
GO
CREATE OR ALTER PROCEDURE dbo.usp_RfDispatch @ActorId int,@PoId int,@Version int
AS
BEGIN
 SET NOCOUNT ON; SET XACT_ABORT ON;
 BEGIN TRY
 BEGIN TRAN; EXEC dbo.usp_LockSharedWorkflow; EXEC dbo.usp_RfActor @ActorId,1;
 DECLARE @RfId int,@Before xml;
 SELECT @RfId=RfId FROM dbo.RfPurchaseOrders WHERE PoId=@PoId AND Version=@Version AND Status='Ordered';
 IF @RfId IS NULL THROW 52012,'PO changed or cannot be dispatched.',1;
 SELECT TOP(1) @Before=AfterData FROM dbo.RfAudit WHERE RfId=@RfId ORDER BY AuditId DESC;
 UPDATE dbo.RfPurchaseOrders SET Status='InTransit',Version=Version+1 WHERE PoId=@PoId;
 EXEC dbo.usp_RfAudit @RfId,@ActorId,'Dispatched',NULL,@Before;
 COMMIT;
 END TRY BEGIN CATCH IF XACT_STATE()<>0 ROLLBACK; THROW; END CATCH;
END;
GO
CREATE OR ALTER PROCEDURE dbo.usp_RfReceive @ActorId int,@PoId int,@Version int,@Token uniqueidentifier,@Lines nvarchar(max)
AS
BEGIN
 SET NOCOUNT ON; SET XACT_ABORT ON;
 BEGIN TRY
 BEGIN TRAN; EXEC dbo.usp_LockSharedWorkflow; EXEC dbo.usp_RfActor @ActorId;
 DECLARE @ReceiptId int,@RfId int,@Status varchar(24),@Ref varchar(40),@Before xml,@x xml=TRY_CONVERT(xml,@Lines),@Role varchar(20)=(SELECT RoleName FROM dbo.Employees WHERE EmployeeId=@ActorId);
 IF @Token IS NULL THROW 52013,'Receipt token required.',1;
 SELECT @ReceiptId=ReceiptId FROM dbo.RfReceipts WHERE SubmissionToken=@Token AND PoId=@PoId AND ReceivedById=@ActorId;
 IF @x IS NULL OR @x.exist('/Lines/Line')=0 THROW 52013,'Enter at least one inspected item.',1;
 DECLARE @L TABLE(ItemId int PRIMARY KEY,Accepted int NOT NULL CHECK(Accepted>=0),Rejected int NOT NULL CHECK(Rejected>=0),Reason nvarchar(255));
 INSERT @L SELECT n.value('@ItemId','int'),n.value('@Accepted','int'),n.value('@Rejected','int'),NULLIF(LTRIM(RTRIM(n.value('@Reason','nvarchar(255)'))),'') FROM @x.nodes('/Lines/Line') t(n);
 IF @ReceiptId IS NOT NULL
 BEGIN
  IF EXISTS(SELECT ItemId,Accepted,Rejected,Reason FROM @L EXCEPT SELECT ItemId,QtyAccepted,QtyRejected,VarianceReason FROM dbo.RfReceiptLines WHERE ReceiptId=@ReceiptId)
  OR EXISTS(SELECT ItemId,QtyAccepted,QtyRejected,VarianceReason FROM dbo.RfReceiptLines WHERE ReceiptId=@ReceiptId EXCEPT SELECT ItemId,Accepted,Rejected,Reason FROM @L)
   THROW 52022,'Receipt already posted; retry payload does not match. Reload the order.',1;
  COMMIT; SELECT @ReceiptId AS Id; RETURN;
 END;
 SELECT @RfId=RfId FROM dbo.RfPurchaseOrders WHERE PoId=@PoId AND Version=@Version AND Status IN ('Ordered','InTransit','PartiallyReceived');
 IF @RfId IS NULL THROW 52012,'PO changed or is closed. Reload.',1;
 IF EXISTS(SELECT 1 FROM @L l LEFT JOIN dbo.RfPurchaseLines p ON p.PoId=@PoId AND p.ItemId=l.ItemId WHERE p.ItemId IS NULL OR (l.Accepted=0 AND l.Rejected=0)) THROW 52014,'Receipt lines must match ordered items and have a quantity.',1;
 IF EXISTS(SELECT 1 FROM @L WHERE Rejected>0 AND Reason IS NULL) THROW 52015,'Rejected items need a reason.',1;
 IF EXISTS(SELECT 1 FROM @L l JOIN dbo.RfPurchaseLines p ON p.PoId=@PoId AND p.ItemId=l.ItemId WHERE CONVERT(bigint,l.Accepted)+l.Rejected>CONVERT(bigint,p.QtyOrdered)-p.QtyReceived AND (l.Reason IS NULL OR @Role<>'Admin')) THROW 52016,'Over-delivery requires an Admin and a recorded reason.',1;
 SELECT TOP(1) @Before=AfterData FROM dbo.RfAudit WHERE RfId=@RfId ORDER BY AuditId DESC;
 INSERT dbo.RfReceipts(PoId,ReceivedById,SubmissionToken) VALUES(@PoId,@ActorId,@Token); SET @ReceiptId=CONVERT(int,SCOPE_IDENTITY());
 SELECT @Ref=ReceiptNumber FROM dbo.RfReceipts WHERE ReceiptId=@ReceiptId;
 INSERT dbo.RfReceiptLines(ReceiptId,ItemId,QtyAccepted,QtyRejected,VarianceReason) SELECT @ReceiptId,ItemId,Accepted,Rejected,Reason FROM @L;
 UPDATE p SET QtyReceived=p.QtyReceived+l.Accepted FROM dbo.RfPurchaseLines p JOIN @L l ON p.ItemId=l.ItemId WHERE p.PoId=@PoId;
 UPDATE i SET CurrentStockQty=i.CurrentStockQty+l.Accepted FROM dbo.Items i JOIN @L l ON l.ItemId=i.ItemId WHERE l.Accepted>0;
 INSERT dbo.InventoryTransactions(TransactionType,ItemId,QtyChange,ReferenceNumber,PerformedById,TriggeredRestockFlag)
 SELECT 'Receiving',l.ItemId,l.Accepted,@Ref,@ActorId,CASE WHEN i.CurrentStockQty<=i.RestockThreshold THEN 1 ELSE 0 END FROM @L l JOIN dbo.Items i ON i.ItemId=l.ItemId WHERE l.Accepted>0;
 -- Preserve the prior workflow's outstanding legacy stock commitments. Any release is a separate ledger entry.
 DECLARE @ItemId int;
 DECLARE received_items CURSOR LOCAL STATIC READ_ONLY FOR SELECT ItemId FROM @L WHERE Accepted>0 ORDER BY ItemId;
 OPEN received_items; FETCH NEXT FROM received_items INTO @ItemId;
 WHILE @@FETCH_STATUS=0 BEGIN EXEC dbo.usp_ReconcileItemRestocks @ItemId,@ActorId; FETCH NEXT FROM received_items INTO @ItemId; END;
 CLOSE received_items; DEALLOCATE received_items;
 SET @Status=CASE WHEN EXISTS(SELECT 1 FROM dbo.RfPurchaseLines WHERE PoId=@PoId AND QtyReceived<QtyOrdered) THEN 'PartiallyReceived' ELSE 'Received' END;
 UPDATE dbo.RfPurchaseOrders SET Status=@Status,Version=Version+1 WHERE PoId=@PoId;
 UPDATE dbo.RfDocuments SET Status=CASE WHEN @Status='Received' AND RequestKind='StockIssue' AND EXISTS(SELECT 1 FROM dbo.RfLines WHERE RfId=@RfId AND Quantity>QtyReleased) THEN 'ReceivedPendingIssue' ELSE @Status END,Version=Version+1,UpdatedAt=SYSUTCDATETIME() WHERE RfId=@RfId;
 EXEC dbo.usp_RfAudit @RfId,@ActorId,'ReceiptPosted',@Ref,@Before;
 DECLARE new_issues CURSOR LOCAL STATIC READ_ONLY FOR SELECT ItemId FROM @L WHERE Accepted>0 ORDER BY ItemId;
 OPEN new_issues; FETCH NEXT FROM new_issues INTO @ItemId;
 WHILE @@FETCH_STATUS=0 BEGIN EXEC dbo.usp_RfReconcileIssues @ItemId,@ActorId; FETCH NEXT FROM new_issues INTO @ItemId; END;
 CLOSE new_issues; DEALLOCATE new_issues;
 COMMIT; SELECT @ReceiptId AS Id;
 END TRY BEGIN CATCH IF XACT_STATE()<>0 ROLLBACK; THROW; END CATCH;
END;
GO
-- Separate legacy history from RF2 so old IDs and previously posted stock are never re-created.
CREATE OR ALTER VIEW dbo.vw_RfLegacyPurchases AS
SELECT p.PurchaseOrderId,p.PoNumber,q.RequisitionNumber AS LegacyRequest,s.SupplierName,p.ApprovalStatus,p.PoStatus,p.OrderDate,
 (SELECT COUNT(*) FROM dbo.Deliveries d WHERE d.PurchaseOrderId=p.PurchaseOrderId) AS ReceiptCount
FROM dbo.PurchaseOrders p LEFT JOIN dbo.Requisitions q ON q.RequisitionId=p.RequisitionId JOIN dbo.Suppliers s ON s.SupplierId=p.SupplierId;
GO

-- Preserve mapped legacy procedure signatures and add the new workflow hook.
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
        IF @IsApproved=1 AND @Requester=@ReviewerId THROW 52007, 'A different Admin must approve an Admin-created requisition.', 1;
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
            EXEC dbo.usp_RfReconcileIssues @ItemId, @ReviewerId;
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
        IF @TransactionType = N'Receiving' AND (EXISTS (SELECT 1 FROM dbo.Deliveries WHERE ReceivingNumber = @ReferenceNumber) OR @ReferenceNumber LIKE N'RCV2-%' OR @ReferenceNumber LIKE N'DLV2-%' OR EXISTS (SELECT 1 FROM dbo.RfReceipts WHERE ReceiptNumber = @ReferenceNumber OR DeliveryNumber = @ReferenceNumber))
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
        EXEC dbo.usp_RfReconcileIssues @ItemId, @PerformedById;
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
        EXEC dbo.usp_RfReconcileIssues @ItemId, @PerformedById;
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

CREATE OR ALTER PROCEDURE dbo.usp_RfCreateLowStock @ActorId int,@ItemId int
AS
BEGIN
 SET NOCOUNT ON; SET XACT_ABORT ON;
 BEGIN TRY
 BEGIN TRAN; EXEC dbo.usp_LockSharedWorkflow; EXEC dbo.usp_RfActor @ActorId;
 DECLARE @Stock int,@Threshold int,@Qty bigint,@Incoming bigint,@Pending bigint,@Due bigint,@Lines nvarchar(max),@Reason nvarchar(255);
 SELECT @Stock=CurrentStockQty,@Threshold=RestockThreshold,@Reason=CONCAT('Inventory replenishment: ',ItemName) FROM dbo.Items WHERE ItemId=@ItemId;
 IF @Stock IS NULL OR @Stock>@Threshold THROW 52018,'Item is not currently below or at reorder level.',1;
 SELECT @Incoming=COALESCE(SUM(Qty),0) FROM (
 SELECT CONVERT(bigint,l.RemainingUndeliveredQty) AS Qty FROM dbo.PurchaseOrderItems l JOIN dbo.PurchaseOrders p ON p.PurchaseOrderId=l.PurchaseOrderId WHERE l.ItemId=@ItemId AND p.ApprovalStatus IN ('Pending','Approved') AND p.PoStatus IN ('Open','PartiallyReceived')
 UNION ALL SELECT CASE WHEN l.QtyOrdered>l.QtyReceived THEN CONVERT(bigint,l.QtyOrdered)-l.QtyReceived ELSE 0 END FROM dbo.RfPurchaseLines l JOIN dbo.RfPurchaseOrders p ON p.PoId=l.PoId WHERE l.ItemId=@ItemId AND p.Status IN ('Ordered','InTransit','PartiallyReceived')) incoming;
 SELECT @Pending=COALESCE(SUM(CONVERT(bigint,l.Quantity)-l.QtyReleased),0) FROM dbo.RfLines l JOIN dbo.RfDocuments d ON d.RfId=l.RfId WHERE l.ItemId=@ItemId AND d.RequestKind IN ('Purchase','Replenishment') AND d.Status IN ('Draft','Submitted','Returned','Approved');
 SELECT @Due=COALESCE(SUM(Qty),0) FROM (
 SELECT CONVERT(bigint,l.QtyRequested)-l.QtyReleased AS Qty FROM dbo.RequisitionItems l JOIN dbo.Requisitions q ON q.RequisitionId=l.RequisitionId WHERE l.ItemId=@ItemId AND q.ApprovalStatus='Approved' AND q.FulfillmentStatus IN ('Open','PendingRestock','PartiallyReleased') AND l.QtyRequested>l.QtyReleased
 UNION ALL SELECT CONVERT(bigint,l.Quantity)-l.QtyReleased FROM dbo.RfLines l JOIN dbo.RfDocuments d ON d.RfId=l.RfId WHERE l.ItemId=@ItemId AND d.RequestKind='StockIssue' AND d.Status IN ('Ordered','PartiallyReceived','ReceivedPendingIssue') AND l.Quantity>l.QtyReleased) commitments;
 SET @Qty=CONVERT(bigint,@Threshold)+1-@Stock-@Incoming-@Pending+@Due;
 IF @Qty<=0 THROW 52019,'Open RFs or purchase orders already cover this replenishment.',1;
 IF @Qty>2147483647 THROW 52020,'Replenishment quantity exceeds supported range.',1;
 SET @Lines=CONVERT(nvarchar(max),(SELECT @ItemId AS [@ItemId],@Qty AS [@Quantity] FOR XML PATH('Line'),ROOT('Lines'),TYPE));
 EXEC dbo.usp_RfSave @ActorId,0,0,@Reason,@Lines,1,'Replenishment';
 COMMIT;
 END TRY BEGIN CATCH IF XACT_STATE()<>0 ROLLBACK; THROW; END CATCH;
END;
GO
