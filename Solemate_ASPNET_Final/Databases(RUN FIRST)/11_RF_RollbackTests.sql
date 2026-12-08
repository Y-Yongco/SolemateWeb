-- Run on a test database after 10_RF_Workflow.sql. Test rows are rolled back.
-- Identity counters can advance even though data is rolled back. Do not run on a live database during use.
USE SolemateDB;
GO
SET NOCOUNT ON;
SET XACT_ABORT ON;
IF OBJECT_ID(N'dbo.usp_RfReceive',N'P') IS NULL THROW 52900,'Run 10_RF_Workflow.sql first.',1;
DECLARE @Pass int=0,@Case int=0;
WHILE @Case<=10
BEGIN
 DECLARE @Tag varchar(36)=CONVERT(varchar(36),NEWID()),@A int,@B int,@S int,@Other int,@I int,@J int,@Supplier int,@Rf int,@Po int,@V int,@Token uniqueidentifier,@X nvarchar(max),@Costs nvarchar(max),@Receive nvarchar(max),@Expected int=0,@Actual int=0,@Msg nvarchar(2048),@Ref varchar(40),@Rf2 int;
 BEGIN TRY
 BEGIN TRAN;
 INSERT dbo.Employees(FullName,RoleName,IsActive) VALUES('RF test admin A','Admin',1); SET @A=CONVERT(int,SCOPE_IDENTITY());
 INSERT dbo.Employees(FullName,RoleName,IsActive) VALUES('RF test admin B','Admin',1); SET @B=CONVERT(int,SCOPE_IDENTITY());
 INSERT dbo.Employees(FullName,RoleName,IsActive) VALUES('RF test staff','Staff',1); SET @S=CONVERT(int,SCOPE_IDENTITY());
 INSERT dbo.Employees(FullName,RoleName,IsActive) VALUES('RF test other staff','Staff',1); SET @Other=CONVERT(int,SCOPE_IDENTITY());
 INSERT dbo.SolemateAccounts(EmployeeId,Username,PasswordHash,PasswordSalt,IsLocked)
 SELECT EmployeeId,CONCAT(LEFT(@Tag,36),'-',EmployeeId),'TEST ONLY','TEST ONLY',0 FROM dbo.Employees WHERE EmployeeId IN (@A,@B,@S,@Other);
 INSERT dbo.Items(ItemName,UnitOfMeasure,CurrentStockQty,RestockThreshold,DefaultUnitCost) VALUES(CONCAT('RF test A ',@Tag),'pcs',3,5,10); SET @I=CONVERT(int,SCOPE_IDENTITY());
 INSERT dbo.Items(ItemName,UnitOfMeasure,CurrentStockQty,RestockThreshold,DefaultUnitCost) VALUES(CONCAT('RF test B ',@Tag),'pcs',10,5,20); SET @J=CONVERT(int,SCOPE_IDENTITY());
 INSERT dbo.Suppliers(SupplierName) VALUES(CONCAT('RF test ',@Tag));SET @Supplier=CONVERT(int,SCOPE_IDENTITY());
 SET @X=CONCAT('<Lines><Line ItemId="',@I,'" Quantity="5"/></Lines>');
 SET @Costs=CONCAT('<Lines><Line ItemId="',@I,'" UnitCost="10.00"/></Lines>');
 SET @Receive=CONCAT('<Lines><Line ItemId="',@I,'" Accepted="2" Rejected="0" Reason=""/></Lines>');
 IF @Case=0
 BEGIN
  -- Admin creates; another admin approves. Return, edit submitted, multi-item resubmit, audit, receipt, retry.
  DECLARE @AdminX nvarchar(max)=CONCAT('<Lines><Line ItemId="',@J,'" Quantity="5"/></Lines>');
  EXEC dbo.usp_RfSave @A,0,0,'admin RF',@AdminX,1,'Purchase';
  SELECT @Rf=RfId,@V=Version,@Ref=RfNumber FROM dbo.RfDocuments WHERE RequesterId=@A AND Reason='admin RF';
  IF @Rf IS NULL OR @Ref<>CONCAT('RF2-',@Rf) THROW 52901,'RF number not generated.',1;
  EXEC dbo.usp_RfTransition @B,@Rf,@V,'Approve',NULL;
  IF NOT EXISTS(SELECT 1 FROM dbo.RfDocuments WHERE RfId=@Rf AND ApprovedById=@B AND Status='Approved') THROW 52902,'Different admin approval failed.',1;
  EXEC dbo.usp_RfSave @S,0,0,'staff RF',@X,0,'Purchase';
  SELECT @Rf2=RfId,@V=Version FROM dbo.RfDocuments WHERE RequesterId=@S AND Reason='staff RF';
  IF @Rf=@Rf2 OR (SELECT RfNumber FROM dbo.RfDocuments WHERE RfId=@Rf2)=@Ref THROW 52903,'RF numbers duplicated.',1;
  EXEC dbo.usp_RfSave @S,@Rf2,@V,'staff RF',@X,1,'Purchase';
  SELECT @V=Version FROM dbo.RfDocuments WHERE RfId=@Rf2;
  EXEC dbo.usp_RfSave @S,@Rf2,@V,'edited by staff',@X,1,'Purchase';
  SELECT @V=Version FROM dbo.RfDocuments WHERE RfId=@Rf2;
  EXEC dbo.usp_RfSave @A,@Rf2,@V,'edited by admin',@X,1,'Purchase';
  SELECT @V=Version FROM dbo.RfDocuments WHERE RfId=@Rf2;
  EXEC dbo.usp_RfTransition @A,@Rf2,@V,'Return','Add another product';
  SELECT @V=Version FROM dbo.RfDocuments WHERE RfId=@Rf2;
  IF NOT EXISTS(SELECT 1 FROM dbo.RfDocuments WHERE RfId=@Rf2 AND Status='Returned') THROW 52904,'Return failed.',1;
  SET @X=CONCAT('<Lines><Line ItemId="',@I,'" Quantity="5"/><Line ItemId="',@J,'" Quantity="2"/></Lines>');
  SET @Costs=CONCAT('<Lines><Line ItemId="',@I,'" UnitCost="10"/><Line ItemId="',@J,'" UnitCost="20"/></Lines>');
  EXEC dbo.usp_RfSave @S,@Rf2,@V,'revised multi-line',@X,1,'Purchase';
  IF (SELECT COUNT(*) FROM dbo.RfLines WHERE RfId=@Rf2)<>2 THROW 52905,'Multi-line revision failed.',1;
  SELECT @V=Version FROM dbo.RfDocuments WHERE RfId=@Rf2;
  EXEC dbo.usp_RfTransition @A,@Rf2,@V,'Approve',NULL;
  SELECT @V=Version FROM dbo.RfDocuments WHERE RfId=@Rf2;
  EXEC dbo.usp_RfCreatePo @A,@Rf2,@V,@Supplier,@Costs;
  SELECT @Po=PoId,@V=Version FROM dbo.RfPurchaseOrders WHERE RfId=@Rf2;
  IF NOT EXISTS(SELECT 1 FROM dbo.RfPurchaseOrders WHERE PoId=@Po AND PoNumber=CONCAT('PO2-',@Po)) OR (SELECT COUNT(*) FROM dbo.RfPurchaseLines WHERE PoId=@Po)<>2 THROW 52906,'PO link or lines invalid.',1;
  EXEC dbo.usp_RfDispatch @A,@Po,@V;
  SELECT @V=Version FROM dbo.RfPurchaseOrders WHERE PoId=@Po;
  SET @Token=NEWID();EXEC dbo.usp_RfReceive @S,@Po,@V,@Token,@Receive;
  EXEC dbo.usp_RfReceive @S,@Po,@V,@Token,@Receive; -- identical retry must not post again
  IF (SELECT CurrentStockQty FROM dbo.Items WHERE ItemId=@I)<>5 OR (SELECT COUNT(*) FROM dbo.RfReceipts WHERE PoId=@Po)<>1 THROW 52907,'Duplicate or partial receiving error.',1;
  IF NOT EXISTS(SELECT 1 FROM dbo.RfDocuments WHERE RfId=@Rf2 AND Status='PartiallyReceived') THROW 52908,'Partial RF state invalid.',1;
  SELECT @V=Version FROM dbo.RfPurchaseOrders WHERE PoId=@Po;SET @Token=NEWID();
  SET @Receive=CONCAT('<Lines><Line ItemId="',@I,'" Accepted="3" Rejected="1" Reason="Damaged extra unit"/><Line ItemId="',@J,'" Accepted="2" Rejected="0" Reason=""/></Lines>');
  EXEC dbo.usp_RfReceive @A,@Po,@V,@Token,@Receive;
  IF (SELECT CurrentStockQty FROM dbo.Items WHERE ItemId=@I)<>8 OR (SELECT CurrentStockQty FROM dbo.Items WHERE ItemId=@J)<>12 THROW 52909,'Accepted quantities did not reconcile to inventory.',1;
  IF NOT EXISTS(SELECT 1 FROM dbo.RfDocuments WHERE RfId=@Rf2 AND Status='Received') THROW 52910,'Completed receipt did not update RF.',1;
  IF EXISTS(SELECT 1 FROM dbo.RfReceipts WHERE PoId=@Po AND (ReceiptNumber<>CONCAT('RCV2-',ReceiptId) OR DeliveryNumber<>CONCAT('DLV2-',ReceiptId))) THROW 52911,'Automatic delivery/receipt numbers invalid.',1;
  IF NOT EXISTS(SELECT 1 FROM dbo.RfAudit WHERE RfId=@Rf2 AND Action='Resubmitted' AND BeforeData IS NOT NULL AND AfterData IS NOT NULL) THROW 52912,'Revision audit missing.',1;
  EXEC dbo.usp_RfSave @S,0,0,'cancel RF',@X,1,'Purchase';
  SELECT @Rf=RfId,@V=Version FROM dbo.RfDocuments WHERE RequesterId=@S AND Reason='cancel RF';
  EXEC dbo.usp_RfTransition @S,@Rf,@V,'Cancel','Not needed';
  IF NOT EXISTS(SELECT 1 FROM dbo.RfDocuments WHERE RfId=@Rf AND Status='Cancelled') THROW 52913,'Staff cancellation failed.',1;
  -- StockIssue: current stock 8, request 10; approval releases 8, PO for only 2, receipt posts +2 then releases 2.
  SET @X=CONCAT('<Lines><Line ItemId="',@I,'" Quantity="10"/></Lines>');
  SET @Costs=CONCAT('<Lines><Line ItemId="',@I,'" UnitCost="10"/></Lines>');
  EXEC dbo.usp_RfSave @S,0,0,'issue RF',@X,1,'StockIssue';
  SELECT @Rf=RfId,@V=Version FROM dbo.RfDocuments WHERE RequesterId=@S AND Reason='issue RF';
  EXEC dbo.usp_RfTransition @A,@Rf,@V,'Approve',NULL;
  IF (SELECT QtyReleased FROM dbo.RfLines WHERE RfId=@Rf AND ItemId=@I)<>8 OR (SELECT CurrentStockQty FROM dbo.Items WHERE ItemId=@I)<>0 THROW 52914,'Stock-first allocation failed.',1;
  SELECT @V=Version FROM dbo.RfDocuments WHERE RfId=@Rf;
  EXEC dbo.usp_RfCreatePo @A,@Rf,@V,@Supplier,@Costs;
  SELECT @Po=PoId,@V=Version FROM dbo.RfPurchaseOrders WHERE RfId=@Rf;
  IF (SELECT QtyOrdered FROM dbo.RfPurchaseLines WHERE PoId=@Po AND ItemId=@I)<>2 THROW 52915,'Shortage order quantity wrong.',1;
  SET @Receive=CONCAT('<Lines><Line ItemId="',@I,'" Accepted="2" Rejected="0" Reason=""/></Lines>');SET @Token=NEWID();
  EXEC dbo.usp_RfReceive @S,@Po,@V,@Token,@Receive;
  IF (SELECT QtyReleased FROM dbo.RfLines WHERE RfId=@Rf AND ItemId=@I)<>10 OR (SELECT CurrentStockQty FROM dbo.Items WHERE ItemId=@I)<>0 THROW 52916,'Stock issue receipt reconciliation failed.',1;
  -- Stock-in resolves an approved shortage before PO issuance.
  SET @X=CONCAT('<Lines><Line ItemId="',@I,'" Quantity="1"/></Lines>');
  EXEC dbo.usp_RfSave @S,0,0,'stock-in RF',@X,1,'StockIssue';SELECT @Rf=RfId,@V=Version FROM dbo.RfDocuments WHERE RequesterId=@S AND Reason='stock-in RF';
  EXEC dbo.usp_RfTransition @A,@Rf,@V,'Approve',NULL;
  SET @Ref=CONCAT('TEST-',@I);EXEC dbo.usp_ProcessInventoryTransaction 'Receiving',@I,1,@Ref,@S;
  IF NOT EXISTS(SELECT 1 FROM dbo.RfDocuments WHERE RfId=@Rf AND Status='Fulfilled') THROW 52917,'Stock-in did not resolve approved shortage.',1;
  EXEC dbo.usp_RfCreateLowStock @S,@I;
  IF NOT EXISTS(SELECT 1 FROM dbo.RfDocuments d JOIN dbo.RfLines l ON l.RfId=d.RfId WHERE d.RequesterId=@S AND d.RequestKind='Replenishment' AND l.ItemId=@I AND l.Quantity=6) THROW 52918,'Low stock RF quantity wrong.',1;
  ROLLBACK;PRINT 'PASS 0: lifecycle, numbers, revision, stock, partial/final receipt, idempotency, stock-first, replenishment';SET @Pass+=1;
 END
 ELSE
 BEGIN
  -- Each negative case starts its own transaction because business procedure errors roll back the entire transaction.
  IF @Case=1 BEGIN EXEC dbo.usp_RfSave @A,0,0,'negative RF',@X,1;SELECT @Rf=RfId,@V=Version FROM dbo.RfDocuments WHERE RequesterId=@A AND Reason='negative RF';SET @Expected=52007;EXEC dbo.usp_RfTransition @A,@Rf,@V,'Approve',NULL;END
  ELSE
  BEGIN
   EXEC dbo.usp_RfSave @S,0,0,'negative RF',@X,1;SELECT @Rf=RfId,@V=Version FROM dbo.RfDocuments WHERE RequesterId=@S AND Reason='negative RF';
   IF @Case=2 BEGIN SET @Expected=52008;EXEC dbo.usp_RfTransition @S,@Rf,@V,'Approve',NULL;END
   IF @Case=3 BEGIN SET @Expected=52001;EXEC dbo.usp_RfSave @Other,@Rf,@V,'forbidden',@X,1;END
   IF @Case=4 BEGIN SET @Expected=52008;EXEC dbo.usp_RfTransition @Other,@Rf,@V,'Cancel',NULL;END
   IF @Case=5 BEGIN SET @Expected=52004;EXEC dbo.usp_RfSave @S,@Rf,0,'stale',@X,1;END
   IF @Case=6 BEGIN SET @Expected=52009;EXEC dbo.usp_RfCreatePo @A,@Rf,@V,@Supplier,@Costs;END
   IF @Case>=7
   BEGIN
    EXEC dbo.usp_RfTransition @A,@Rf,@V,'Approve',NULL;SELECT @V=Version FROM dbo.RfDocuments WHERE RfId=@Rf;
    IF @Case=7 BEGIN SET @Expected=52005;EXEC dbo.usp_RfSave @S,@Rf,@V,'locked',@X,1;END
    EXEC dbo.usp_RfCreatePo @A,@Rf,@V,@Supplier,@Costs;
    SELECT @Po=PoId,@V=Version FROM dbo.RfPurchaseOrders WHERE RfId=@Rf;SET @Token=NEWID();
    IF @Case=8 BEGIN SET @Expected=52016;SET @Receive=CONCAT('<Lines><Line ItemId="',@I,'" Accepted="6" Rejected="0" Reason=""/></Lines>');EXEC dbo.usp_RfReceive @A,@Po,@V,@Token,@Receive;END
    IF @Case=9 BEGIN SET @Expected=52016;SET @Receive=CONCAT('<Lines><Line ItemId="',@I,'" Accepted="6" Rejected="0" Reason="Over"/></Lines>');EXEC dbo.usp_RfReceive @S,@Po,@V,@Token,@Receive;END
    IF @Case=10 BEGIN SELECT @V=Version FROM dbo.RfDocuments WHERE RfId=@Rf;SET @Expected=52009;EXEC dbo.usp_RfCreatePo @A,@Rf,@V,@Supplier,@Costs;END
   END
  END;
  IF XACT_STATE()<>0 ROLLBACK;
  THROW 52919,'Expected rejection did not occur.',1;
 END;
 END TRY
 BEGIN CATCH
  SET @Actual=ERROR_NUMBER();SET @Msg=ERROR_MESSAGE();IF XACT_STATE()<>0 ROLLBACK;
  IF @Case>0 AND @Expected<>0 AND @Actual=@Expected BEGIN PRINT CONCAT('PASS ',@Case,': expected error ',@Actual,' - ',@Msg);SET @Pass+=1;END
  ELSE BEGIN PRINT CONCAT('FAIL ',@Case,': ',@Actual,' ',@Msg);THROW;END;
 END CATCH;
 SET @Case+=1;
END;
IF @Pass<>11 THROW 52920,'Unexpected test count.',1;
PRINT 'PASS: all 11 test cases. Test data rolled back.';
GO
