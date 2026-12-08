-- Read-only cutover report. Run in SSMS before retiring the old application.
-- No records, stock, procedures, tables or migrations are modified.
USE SolemateDB;
GO
SELECT q.RequisitionId,q.RequisitionNumber,q.ApprovalStatus,q.FulfillmentStatus
FROM dbo.Requisitions q
WHERE q.ApprovalStatus IN ('Pending','ReturnedForRevision')
   OR (q.ApprovalStatus='Approved' AND q.FulfillmentStatus IN ('Open','PendingRestock','PartiallyReleased'))
ORDER BY q.RequisitionId;
SELECT p.PurchaseOrderId,p.PoNumber,p.ApprovalStatus,p.PoStatus,l.ItemId,l.QtyOrdered,l.QtyReceivedCumulative,l.RemainingUndeliveredQty
FROM dbo.PurchaseOrders p LEFT JOIN dbo.PurchaseOrderItems l ON l.PurchaseOrderId=p.PurchaseOrderId
WHERE p.PoStatus IN ('Open','PartiallyReceived') AND p.ApprovalStatus IN ('Pending','Approved')
ORDER BY p.PurchaseOrderId,l.ItemId;
SELECT RestockId,RequisitionId,ItemId,QuantityNeeded,QuantityReceived,Status FROM dbo.SolemateRestocks WHERE Status='PendingRestock';
SELECT EstimateId,RequisitionId,ItemId,Qty,RecordedAt FROM dbo.PurchaseEstimates WHERE PurchaseOrderId IS NULL;
SELECT DeliveryId,ReceivingNumber,PurchaseOrderId,RequisitionId,ShipmentStatus FROM dbo.Deliveries WHERE ShipmentStatus<>'Completed';
-- Historical order references remain readable, including closed orders.
SELECT * FROM dbo.vw_RfLegacyPurchases ORDER BY PurchaseOrderId DESC;
