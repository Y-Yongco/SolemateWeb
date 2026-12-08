-- Run on a TEST database after 08_SharedWorkflow.sql. Requires existing active Admin/Staff.
-- All test data is rolled back, although SQL identity values may advance.
USE SolemateDB;
GO
SET NOCOUNT ON;
SET XACT_ABORT ON;
BEGIN TRY
    BEGIN TRANSACTION;
    DECLARE @Admin INT, @Staff INT, @Item INT, @Supplier INT, @Req INT, @Po INT, @Estimate INT, @Delivery INT;
    DECLARE @Req2 INT, @Req3 INT, @Req4 INT;
    SELECT @Admin = MIN(EmployeeId) FROM dbo.Employees WHERE IsActive=1 AND RoleName=N'Admin';
    SELECT @Staff = MIN(EmployeeId) FROM dbo.Employees WHERE IsActive=1 AND RoleName=N'Staff';
    IF @Admin IS NULL OR @Staff IS NULL THROW 51900, 'Active Admin and Staff required.', 1;
    DECLARE @Tag NVARCHAR(32) = REPLACE(CONVERT(NVARCHAR(36), NEWID()), N'-', N'');
    DECLARE @ItemName NVARCHAR(120) = N'Workflow test ' + @Tag;
    DECLARE @Reference NVARCHAR(40) = N'T1-' + @Tag, @PoNumber NVARCHAR(40) = N'PO-' + @Tag;
    DECLARE @Rcv1 NVARCHAR(40) = N'D1-' + @Tag, @Rcv2 NVARCHAR(40) = N'D2-' + @Tag;
    DECLARE @Ref2 NVARCHAR(40) = N'T2-' + @Tag, @Ref3 NVARCHAR(40) = N'T3-' + @Tag, @Ref4 NVARCHAR(40) = N'T4-' + @Tag;
    DECLARE @StockIn1 NVARCHAR(60) = N'S1-' + @Tag, @StockIn2 NVARCHAR(60) = N'S2-' + @Tag;
    INSERT dbo.Items(ItemName, UnitOfMeasure, DefaultUnitCost, RestockThreshold, CurrentStockQty)
    VALUES (@ItemName, N'pcs', 10, 0, 3);
    SET @Item = SCOPE_IDENTITY();
    INSERT dbo.Suppliers(SupplierName) VALUES (@ItemName);
    SET @Supplier = SCOPE_IDENTITY();

    EXEC dbo.usp_CreateRequisition @Reference, @Staff, N'Integration smoke test', @Item, NULL, 8;
    SELECT @Req = RequisitionId FROM dbo.Requisitions WHERE RequisitionNumber=@Reference;
    EXEC dbo.usp_ReviewRequisition @Req, @Admin, 1, N'Test approval';
    IF NOT EXISTS (SELECT 1 FROM dbo.SolemateRestocks WHERE RequisitionId=@Req AND QuantityNeeded=5 AND Status=N'PendingRestock')
        THROW 51901, 'Shortage did not create linked restock.', 1;
    IF NOT EXISTS (SELECT 1 FROM dbo.vw_PurchasingNeeds WHERE RequisitionId=@Req AND ItemId=@Item AND SuggestedQty=5)
        THROW 51902, 'Purchasing did not receive the shortage.', 1;
    IF (SELECT CurrentStockQty FROM dbo.Items WHERE ItemId=@Item)<>3 THROW 51903, 'Shortage approval deducted stock.', 1;

    EXEC dbo.usp_RecordPurchaseEstimate @Supplier, @Item, @Req, 5, 10, @Tag, @Staff;
    SELECT @Estimate=EstimateId FROM dbo.PurchaseEstimates WHERE VendorReference=@Tag AND ItemId=@Item;
    EXEC dbo.usp_CreateDraftFromEstimate @Estimate, @PoNumber, @Staff;
    SELECT @Po=PurchaseOrderId FROM dbo.PurchaseOrders WHERE PoNumber=@PoNumber;
    EXEC dbo.usp_ReviewPurchasingDraft @Po, @Admin, 1, 1000, 1000, N'Test budget';
    EXEC dbo.usp_MarkPurchaseOrderIssued @Po, @Staff;
    IF EXISTS (SELECT 1 FROM dbo.vw_PurchasingNeeds WHERE RequisitionId=@Req AND SuggestedQty>0)
        THROW 51904, 'Already ordered quantities were suggested again.', 1;

    INSERT dbo.Deliveries(ReceivingNumber,DeliverySourceType,PurchaseOrderId,ReceivedById,DateReceived,ShipmentStatus)
    VALUES(@Rcv1,N'Supplier',@Po,@Staff,CAST(GETDATE() AS DATE),N'In Transit');
    SET @Delivery=SCOPE_IDENTITY();
    EXEC dbo.usp_ReceiveDeliveryItem @Delivery,@Item,5,2,3,N'Partial',N'Three short',@Staff;
    IF (SELECT CurrentStockQty FROM dbo.Items WHERE ItemId=@Item)<>5 THROW 51905,'Partial receipt did not add exactly two units.',1;
    IF NOT EXISTS(SELECT 1 FROM dbo.PurchaseOrderItems WHERE PurchaseOrderId=@Po AND QtyReceivedCumulative=2 AND RemainingUndeliveredQty=3)
        THROW 51906,'Partial PO balance incorrect.',1;
    IF NOT EXISTS(SELECT 1 FROM dbo.SolemateRestocks WHERE RequisitionId=@Req AND QuantityReceived=2 AND Status=N'PendingRestock')
        THROW 51907,'Partial receipt not linked to restock.',1;
    EXEC dbo.usp_FinalizeDelivery @Delivery,N'Partial',@Admin;
    IF (SELECT CurrentStockQty FROM dbo.Items WHERE ItemId=@Item)<>5 THROW 51908,'Finalization reposted inventory.',1;

    INSERT dbo.Deliveries(ReceivingNumber,DeliverySourceType,PurchaseOrderId,ReceivedById,DateReceived,ShipmentStatus)
    VALUES(@Rcv2,N'Supplier',@Po,@Staff,CAST(GETDATE() AS DATE),N'In Transit');
    SET @Delivery=SCOPE_IDENTITY();
    EXEC dbo.usp_ReceiveDeliveryItem @Delivery,@Item,3,3,0,N'Good',NULL,@Staff;
    IF (SELECT CurrentStockQty FROM dbo.Items WHERE ItemId=@Item)<>0 THROW 51909,'Final receipt/release reconciliation should be 3+2+3-8=0.',1;
    IF NOT EXISTS(SELECT 1 FROM dbo.PurchaseOrders WHERE PurchaseOrderId=@Po AND PoStatus=N'Completed')
        THROW 51910,'PO not completed.',1;
    IF NOT EXISTS(SELECT 1 FROM dbo.SolemateRestocks WHERE RequisitionId=@Req AND QuantityReceived=5 AND Status=N'Completed')
        THROW 51911,'Restock not completed.',1;
    IF NOT EXISTS(SELECT 1 FROM dbo.Requisitions q JOIN dbo.RequisitionItems l ON l.RequisitionId=q.RequisitionId
        WHERE q.RequisitionId=@Req AND q.FulfillmentStatus=N'Completed' AND l.QtyReleased=8)
        THROW 51912,'Requisition not fulfilled.',1;
    IF (SELECT COUNT(*) FROM dbo.InventoryTransactions WHERE ItemId=@Item AND ReferenceNumber=@Reference AND QtyChange=-8)<>1
        THROW 51913,'Release must be posted exactly once.',1;
    EXEC dbo.usp_FinalizeDelivery @Delivery,N'Completed',@Admin;

    -- Normal stock-in and sufficient-stock approval.
    EXEC dbo.usp_ProcessInventoryTransaction N'Receiving',@Item,10,@StockIn1,@Staff;
    EXEC dbo.usp_CreateRequisition @Ref2,@Staff,N'Sufficient stock',@Item,NULL,2;
    SELECT @Req2=RequisitionId FROM dbo.Requisitions WHERE RequisitionNumber=@Ref2;
    EXEC dbo.usp_ReviewRequisition @Req2,@Admin,1,N'Test';
    IF (SELECT CurrentStockQty FROM dbo.Items WHERE ItemId=@Item)<>8 OR EXISTS(SELECT 1 FROM dbo.SolemateRestocks WHERE RequisitionId=@Req2)
        THROW 51914,'Sufficient-stock branch incorrect.',1;

    -- Multiple outstanding requests must not count the same stock twice.
    EXEC dbo.usp_CreateRequisition @Ref3,@Staff,N'FIFO first',@Item,NULL,10;
    SELECT @Req3=RequisitionId FROM dbo.Requisitions WHERE RequisitionNumber=@Ref3;
    EXEC dbo.usp_ReviewRequisition @Req3,@Admin,1,N'Test';
    EXEC dbo.usp_CreateRequisition @Ref4,@Staff,N'FIFO second',@Item,NULL,5;
    SELECT @Req4=RequisitionId FROM dbo.Requisitions WHERE RequisitionNumber=@Ref4;
    EXEC dbo.usp_ReviewRequisition @Req4,@Admin,1,N'Test';
    IF NOT EXISTS(SELECT 1 FROM dbo.vw_PurchasingNeeds WHERE RequisitionId=@Req3 AND SuggestedQty=2)
       OR NOT EXISTS(SELECT 1 FROM dbo.vw_PurchasingNeeds WHERE RequisitionId=@Req4 AND SuggestedQty=5)
        THROW 51915,'Stock was allocated more than once across requisitions.',1;
    EXEC dbo.usp_ProcessInventoryTransaction N'Receiving',@Item,7,@StockIn2,@Staff;
    IF (SELECT CurrentStockQty FROM dbo.Items WHERE ItemId=@Item)<>0
       OR (SELECT COUNT(*) FROM dbo.Requisitions WHERE RequisitionId IN(@Req3,@Req4) AND FulfillmentStatus=N'Completed')<>2
        THROW 51916,'Inventory stock-in failed to reconcile pending requisitions.',1;
    ROLLBACK TRANSACTION;
    PRINT 'PASS: shortage, purchasing, issued PO, partial/full receipts, stock ledger, normal release and FIFO. Test data rolled back.';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT>0 ROLLBACK TRANSACTION;
    THROW;
END CATCH;
GO
