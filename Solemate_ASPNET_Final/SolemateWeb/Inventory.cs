using System;
using System.Data;
using System.Linq;
using System.Xml.Linq;
using SolemateInventoryApp;

namespace SolemateWeb
{
    public partial class WorkspacePage
    {
        private void InventoryNav(){Add("<div class='actions'>");Link("inventory","Products");Link("stockin","Stock in",true);Link("stockout","Stock out");Link("movements","Transaction history");Link("alerts","Inventory notifications");Add("</div>");}
        private void Inventory()
        {
            Heading("Inventory","Current stock and reorder levels");InventoryNav();var products=Flow.Products();Add("<div class='metrics'>");Metric("Products",products.Rows.Count);Metric("At reorder level",products.Rows.Cast<DataRow>().Count(r=>I(r,"CurrentStockQty")<=I(r,"RestockThreshold")));using(var db=DbHelper.CreateContext())Metric("Stock movements",db.InventoryTransactions.Count());Add("</div>");
            using(var db=DbHelper.CreateContext())
            {
                var rows=db.Items.OrderBy(i=>i.ItemName).Select(i=>new{ i.ItemId,i.ItemName,i.UnitOfMeasure,i.DefaultUnitCost,i.CurrentStockQty,i.RestockThreshold,RestockStatus=i.CurrentStockQty<=0?"OUT OF STOCK":i.CurrentStockQty<=i.RestockThreshold?"LOW STOCK":"IN STOCK"}).ToList();
                Table(ToData(rows),r=>I(r,"CurrentStockQty")<=I(r,"RestockThreshold")?"<form method='post' action='"+Url("inventory")+"'><input type='hidden' name='csrf' value='"+H(Csrf)+"'><input type='hidden' name='item' value='"+I(r,"ItemId")+"'><button name='action' value='lowstock' data-confirm='Submit a replenishment RF for this product?'>Create RF</button></form>":"", "ItemId");
            }
        }
        private static DataTable ToData<T>(System.Collections.Generic.IEnumerable<T> rows)
        {
            var t=new DataTable();var props=typeof(T).GetProperties();foreach(var p in props)t.Columns.Add(p.Name,Nullable.GetUnderlyingType(p.PropertyType)??p.PropertyType);foreach(var r in rows)t.Rows.Add(props.Select(p=>p.GetValue(r,null)??DBNull.Value).ToArray());return t;
        }
        private void StockForm()
        {
            bool incoming=view=="stockin";Heading(incoming?"Stock in":"Stock out",incoming?"For PO-linked deliveries use Purchasing → Receive / inspect.":"Issue available stock; an insufficient balance submits a StockIssue RF instead.");InventoryNav();Add("<section class='card narrow'>");StartForm();
            Select("item","Product",new[]{new System.Collections.Generic.KeyValuePair<string,string>("","Select a product")}.Concat(Flow.Products().Rows.Cast<DataRow>().Select(p=>new System.Collections.Generic.KeyValuePair<string,string>(S(p,"ItemId"),S(p,"ItemName")+" — stock "+S(p,"CurrentStockQty")+", reorder "+S(p,"RestockThreshold")))),Val("item",""));
            Field("qty",incoming?"Accepted quantity":"Issuance quantity",Val("qty",1),"number","min='1' step='1' required");
            string op=IssueOperation(view,DbHelper.GenerateReferenceNumber(incoming?"RCV":"ISS"));Hidden("operation",op);string reference=OperationReference(op);Add("<p>Reference: "+H(reference)+" (automatically generated)</p><label class='check'><input type='checkbox' name='confirmed' value='yes' required> "+(incoming?"I confirm inspection and accepted quantity.":"I confirm authorization and issuance quantity.")+"</label>");Button("stock",incoming?"Record stock in":"Record stock out",false,true);EndForm();Add("</section>");
        }
        private void Movements()
        {
            Heading("Stock movement history","Current stock is the present balance, not a historical running balance.");InventoryNav();using(var db=DbHelper.CreateContext())
            {
                var rows=(from tx in db.InventoryTransactions join it in db.Items on tx.ItemId equals it.ItemId join emp in db.Employees on tx.PerformedById equals emp.EmployeeId orderby tx.TransactionTimestamp descending select new {tx.TransactionId,tx.ReferenceNumber,tx.TransactionType,it.ItemName,tx.QtyChange,CurrentStock=it.CurrentStockQty,PerformedBy=emp.FullName,emp.RoleName,tx.TransactionTimestamp,tx.TriggeredRestockFlag}).ToList();Table(ToData(rows),null,"TransactionId");
            }
        }
        private void Notifications(){Heading("Notifications","Your account alerts");Table(SolemateSystem.Database.GetNotifications(actor));Link("alerts","Inventory notifications");}
        private void InventoryNotifications(){Heading("Inventory notifications","Stock movements and low-stock alerts");InventoryNav();Link("alerts","All");Link("alerts&unread=1","Unread only");StartForm();Button("readall","Mark all as read",true,true);EndForm();Table(ToData(NotificationService.GetNotifications(Q("unread")=="1")),r=>Convert.ToBoolean(r["IsRead"])?"":"<form method='post' action='"+Url("alerts")+"'><input type='hidden' name='csrf' value='"+H(Csrf)+"'><input type='hidden' name='notification' value='"+I(r,"NotificationId")+"'><button name='action' value='read'>Mark read</button></form>","NotificationId","ItemId","PerformedById","IsRead");}
        private void InventoryPost()
        {
            string action=F("action");if(view=="alerts") {if(action=="readall")NotificationService.MarkAllAsRead();else if(action=="read")NotificationService.MarkAsRead(N(F("notification"),1));else throw new ArgumentException("Invalid notification action.");Go("alerts","Notifications updated.");return;}
            int id=N(F("item"),1);
            if(view=="inventory") {if(action!="lowstock")throw new ArgumentException("Invalid inventory action.");using(var db=DbHelper.CreateContext())using(var result=db.usp_RfCreateLowStock(actor.EmployeeId,id)){int rf=result.Single().Id.Value;Go("rfdetail&id="+rf,"RF2-"+rf+" submitted for approval.");}return;}
            if(action!="stock"||F("confirmed")!="yes")throw new ArgumentException("Confirm the transaction first.");bool incoming=view=="stockin";int qty=N(F("qty"),1);string reference=RequireOperation(view).Reference;
            int available,reorder;string name;
            using(var db=DbHelper.CreateContext()){var item=db.Items.Single(i=>i.ItemId==id);available=item.CurrentStockQty;reorder=item.RestockThreshold;name=item.ItemName;}
            if(!incoming&&available<qty)
            {
                // Same shortage decision and payload as StockOutForm. Guard repeated web submissions in this session.
                string xml=new XElement("Lines",new XElement("Line",new XAttribute("ItemId",id),new XAttribute("Quantity",qty))).ToString(SaveOptions.DisableFormatting);
                using(var db=DbHelper.CreateContext())using(var result=db.usp_RfSave(actor.EmployeeId,0,0,"Inventory issuance shortage: "+name,xml,true,"StockIssue")){int rf=result.Single().Id.Value;FinishOperation();Go("rfdetail&id="+rf,"Insufficient stock. RF2-"+rf+" submitted for approval.");}return;
            }
            int updated=0;bool low=false;using(var db=DbHelper.CreateContext())using(var results=db.usp_ProcessInventoryTransaction(incoming?"Receiving":"Releasing",id,qty,reference,actor.EmployeeId)){var result=results.FirstOrDefault();if(result!=null){updated=result.UpdatedStockQty??0;low=result.RestockAlertTriggered==true;}}
            FinishOperation();
            // Preserve existing inventory notification behavior; stock has already committed if an alert fails.
            try {NotificationService.CreateNotification((incoming?"Stock-In Recorded: ":"Stock-Out Issued: ")+name,string.Format("{0} {1}{2} unit(s) under Ref {3} by {4}. Balance: {5}.",incoming?"Received":"Issued",incoming?"+":"-",qty,reference,actor.FullName,updated),incoming?"StockIn":"StockOut",reference,id,actor.EmployeeId);if(low)NotificationService.CreateNotification("Low-Stock Alert: "+name,string.Format("'{0}' is at or below reorder threshold ({1}). Current stock: {2}.",name,reorder,updated),"LowStock",reference,id,actor.EmployeeId);}
            catch(Exception ex){System.Diagnostics.Trace.TraceError(ex.ToString());Go("movements","Stock transaction posted. Notification failed; review the history before retrying. Reference: "+reference);return;}
            Go("inventory","Stock transaction complete. Reference: "+reference+"; updated balance: "+updated+(low?". Low-stock alert triggered.":"."));
        }
    }
}
