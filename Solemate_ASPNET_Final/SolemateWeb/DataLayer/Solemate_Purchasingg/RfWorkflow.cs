using System;
using System.Data;
using System.Linq;
using System.Xml.Linq;
using Solemate_Purchasingg;

namespace SolematePurchasing.Data
{
    // New workflow uses parameterized LINQ to SQL ExecuteQuery/ExecuteCommand.
    // Existing generated DBML entities and procedure signatures remain unchanged.
    public sealed class RfWorkflow
    {
        private readonly int actor;
        public RfWorkflow(int actorId) { actor = actorId; }
        private T Read<T>(Func<SolemateDataContext,T> action)
        {
            using (var db = Db.Open()) { db.usp_RfActor(actor,false); return action(db); }
        }
        private DataTable Table<T>(string query, params object[] args)
        {
            return Db.Query(db => { db.usp_RfActor(actor,false); return db.ExecuteQuery<T>(query,args).ToList(); });
        }
        public DataTable Requests(bool purchasing)
        {
            return Table<RequestRow>(@"SELECT d.RfId,d.RfNumber,d.RequesterId,e.FullName AS Requester,d.Status,d.Version,d.Reason,d.RequestKind,d.CreatedAt,d.UpdatedAt,
                (SELECT COUNT(*) FROM dbo.RfLines l WHERE l.RfId=d.RfId) AS Lines,
                COALESCE(p.PoNumber,'') AS PoNumber,COALESCE(a.FullName,'') AS ApprovedBy
                FROM dbo.RfDocuments d JOIN dbo.Employees e ON e.EmployeeId=d.RequesterId LEFT JOIN dbo.Employees a ON a.EmployeeId=d.ApprovedById LEFT JOIN dbo.RfPurchaseOrders p ON p.RfId=d.RfId
                WHERE (({1}=1 AND d.Status IN ('Approved','Ordered','PartiallyReceived','Received','ReceivedPendingIssue')) OR ({1}=0 AND (d.RequesterId={0} OR EXISTS(SELECT 1 FROM dbo.Employees WHERE EmployeeId={0} AND RoleName='Admin'))))
                ORDER BY d.RfId DESC",actor,purchasing?1:0);
        }
        public DataTable Products() { return Table<ProductRow>("SELECT ItemId,ItemName,CurrentStockQty,RestockThreshold,DefaultUnitCost FROM dbo.Items ORDER BY ItemName"); }
        public DataTable Suppliers() { return Table<SupplierRow>("SELECT SupplierId,SupplierName FROM dbo.Suppliers ORDER BY SupplierName"); }
        public DataTable Lines(int rfId)
        {
            return Table<LineRow>(@"SELECT l.ItemId,i.ItemName,l.Quantity,l.QtyReleased,CASE WHEN d.Status IN ('Draft','Submitted','Returned','Approved') THEN l.Quantity-l.QtyReleased ELSE 0 END AS QuantityToOrder,i.CurrentStockQty,CASE WHEN i.CurrentStockQty<=i.RestockThreshold THEN 'LOW STOCK' ELSE 'OK' END AS StockStatus,i.DefaultUnitCost FROM dbo.RfLines l JOIN dbo.Items i ON i.ItemId=l.ItemId JOIN dbo.RfDocuments d ON d.RfId=l.RfId
                WHERE l.RfId={1} AND (d.RequesterId={0} OR d.Status IN ('Approved','Ordered','PartiallyReceived','Received','ReceivedPendingIssue') OR EXISTS(SELECT 1 FROM dbo.Employees WHERE EmployeeId={0} AND RoleName='Admin')) ORDER BY i.ItemName",actor,rfId);
        }
        public DataTable Orders()
        {
            return Table<OrderRow>(@"SELECT p.PoId,p.PoNumber,p.RfId,d.RfNumber,s.SupplierName,p.Status,p.Version,p.CreatedAt,
                (SELECT SUM(CONVERT(decimal(28,2),l.QtyOrdered)*l.UnitCost) FROM dbo.RfPurchaseLines l WHERE l.PoId=p.PoId) AS TotalCost
                FROM dbo.RfPurchaseOrders p JOIN dbo.RfDocuments d ON d.RfId=p.RfId JOIN dbo.Suppliers s ON s.SupplierId=p.SupplierId ORDER BY p.PoId DESC");
        }
        public DataTable OrderLines(int poId)
        {
            return Table<OrderLineRow>(@"SELECT l.ItemId,i.ItemName,l.QtyOrdered,l.QtyReceived,CASE WHEN l.QtyOrdered>l.QtyReceived THEN l.QtyOrdered-l.QtyReceived ELSE 0 END AS Remaining,l.UnitCost,i.CurrentStockQty
                FROM dbo.RfPurchaseLines l JOIN dbo.Items i ON i.ItemId=l.ItemId WHERE l.PoId={0} ORDER BY i.ItemName",poId);
        }
        public DataTable Receipts(int poId)
        {
            return Table<ReceiptRow>(@"SELECT r.ReceiptNumber,r.DeliveryNumber,p.PoNumber,d.RfNumber,i.ItemName,l.QtyAccepted,l.QtyRejected,l.VarianceReason,e.FullName AS ReceivedBy,r.ReceivedAt
                FROM dbo.RfReceipts r JOIN dbo.RfReceiptLines l ON l.ReceiptId=r.ReceiptId JOIN dbo.Items i ON i.ItemId=l.ItemId JOIN dbo.RfPurchaseOrders p ON p.PoId=r.PoId JOIN dbo.RfDocuments d ON d.RfId=p.RfId JOIN dbo.Employees e ON e.EmployeeId=r.ReceivedById WHERE ({0}=0 OR r.PoId={0}) ORDER BY r.ReceiptId DESC,i.ItemName",poId);
        }
        public DataTable History(int rfId)
        {
            return Table<AuditRow>(@"SELECT a.AtUtc,e.FullName AS Actor,a.Action,a.Notes,CONVERT(nvarchar(max),a.BeforeData) AS BeforeData,CONVERT(nvarchar(max),a.AfterData) AS AfterData
                FROM dbo.RfAudit a JOIN dbo.Employees e ON e.EmployeeId=a.ActorId JOIN dbo.RfDocuments d ON d.RfId=a.RfId WHERE a.RfId={1} AND (d.RequesterId={0} OR EXISTS(SELECT 1 FROM dbo.Employees WHERE EmployeeId={0} AND RoleName='Admin')) ORDER BY a.AuditId DESC",actor,rfId);
        }
        public int Save(int id,int version,string reason,XElement lines,bool submit,string kind="Purchase")
        { return Read(db => { using(var result=db.usp_RfSave(actor,id,version,reason,lines.ToString(SaveOptions.DisableFormatting),submit,kind)) return result.Single().Id.Value; }); }
        public void Transition(int id,int version,string action,string notes)
        { Read(db => db.usp_RfTransition(actor,id,version,action,notes??"")); }
        public int CreatePo(int id,int version,int supplier,XElement lines)
        { return Read(db => { using(var result=db.usp_RfCreatePo(actor,id,version,supplier,lines.ToString(SaveOptions.DisableFormatting))) return result.Single().Id.Value; }); }
        public void Dispatch(int id,int version)
        { Read(db => db.usp_RfDispatch(actor,id,version)); }
        public int Receive(int id,int version,Guid token,XElement lines)
        { return Read(db => { using(var result=db.usp_RfReceive(actor,id,version,token,lines.ToString(SaveOptions.DisableFormatting))) return result.Single().Id.Value; }); }
    }
    public class RequestRow { public int RfId{get;set;} public string RfNumber{get;set;} public int RequesterId{get;set;} public string Requester{get;set;} public string Status{get;set;} public int Version{get;set;} public string Reason{get;set;} public string RequestKind{get;set;} public DateTime CreatedAt{get;set;} public DateTime UpdatedAt{get;set;} public int Lines{get;set;} public string PoNumber{get;set;} public string ApprovedBy{get;set;} }
    public class ProductRow { public int ItemId{get;set;} public string ItemName{get;set;} public int CurrentStockQty{get;set;} public int RestockThreshold{get;set;} public decimal DefaultUnitCost{get;set;} }
    public class SupplierRow { public int SupplierId{get;set;} public string SupplierName{get;set;} }
    public class LineRow { public int ItemId{get;set;} public string ItemName{get;set;} public int Quantity{get;set;} public int QtyReleased{get;set;} public int QuantityToOrder{get;set;} public int CurrentStockQty{get;set;} public string StockStatus{get;set;} public decimal DefaultUnitCost{get;set;} }
    public class OrderRow { public int PoId{get;set;} public string PoNumber{get;set;} public int RfId{get;set;} public string RfNumber{get;set;} public string SupplierName{get;set;} public string Status{get;set;} public int Version{get;set;} public DateTime CreatedAt{get;set;} public decimal TotalCost{get;set;} }
    public class OrderLineRow { public int ItemId{get;set;} public string ItemName{get;set;} public int QtyOrdered{get;set;} public int QtyReceived{get;set;} public int Remaining{get;set;} public decimal UnitCost{get;set;} public int CurrentStockQty{get;set;} }
    public class ReceiptRow { public string ReceiptNumber{get;set;} public string DeliveryNumber{get;set;} public string PoNumber{get;set;} public string RfNumber{get;set;} public string ItemName{get;set;} public int QtyAccepted{get;set;} public int QtyRejected{get;set;} public string VarianceReason{get;set;} public string ReceivedBy{get;set;} public DateTime ReceivedAt{get;set;} }
    public class AuditRow { public DateTime AtUtc{get;set;} public string Actor{get;set;} public string Action{get;set;} public string Notes{get;set;} public string BeforeData{get;set;} public string AfterData{get;set;} }
}
