using System;
using System.Collections.Generic;
using System.Data;
using System.Globalization;
using System.Linq;
using System.Xml.Linq;

namespace SolemateWeb
{
    public partial class WorkspacePage
    {
        private static DataRow Row(DataTable table,string key,int id)
        { var row=table.Rows.Cast<DataRow>().SingleOrDefault(r=>I(r,key)==id); if(row==null)throw new InvalidOperationException("Document not found or access denied."); return row; }
        private DataRow Rf(bool purchase=false) { return Row(Flow.Requests(purchase),"RfId",Id); }
        private DataRow Po() { return Row(Flow.Orders(),"PoId",Id); }
        private bool Owner(DataRow r) { return I(r,"RequesterId")==actor.EmployeeId; }
        private bool Editable(DataRow r) { string s=S(r,"Status"); return (new[]{"Draft","Submitted","Returned"}.Contains(s)&&Owner(r))||(s=="Submitted"&&actor.IsAdmin); }
        private bool Receivable(DataRow r) { return new[]{"Ordered","InTransit","PartiallyReceived"}.Contains(S(r,"Status")); }
        private void PurchaseNav() { Add("<div class='actions'>"); Link("purchasing","Approved RFs"); Link("orders","Purchase orders"); Link("receipts","Receipts"); Add("</div>"); }
        private void RfList(bool purchasing)
        {
            Heading(purchasing?"Purchasing & delivery":"Requisitions",purchasing?"Approved requests, purchase orders and receiving":"Create, submit, review and track requests");
            if(purchasing)PurchaseNav();else Link("rfedit","+ New RF",true);
            var t=Flow.Requests(purchasing);
            Table(t,r=>RowLink((purchasing?"rfdetail&purchase=1&id=":"rfdetail&id=")+I(r,"RfId"),"View RF")+(purchasing&&actor.IsAdmin&&S(r,"Status")=="Approved"?" · "+RowLink("poedit&id="+I(r,"RfId"),"Create PO"):""),"RfId","RequesterId","Version");
        }
        private void RfDetail()
        {
            bool purchasing=Q("purchase")=="1"; var r=Rf(purchasing); string status=S(r,"Status");
            Heading(S(r,"RfNumber"),S(r,"Requester")+" · "+S(r,"RequestKind")+" · "+status);
            Add("<section class='card'><p><strong>Purpose:</strong> "+H(S(r,"Reason"))+"</p><p>Approved by: "+H(S(r,"ApprovedBy"))+" · PO: "+H(S(r,"PoNumber"))+"</p>");
            Link(purchasing?"purchasing":"rf","Back to list");
            if(!purchasing&&Editable(r))Link("rfedit&id="+Id,"Edit / resubmit",true);
            if(purchasing&&actor.IsAdmin&&status=="Approved")Link("poedit&id="+Id,"Create purchase order",true);
            if(!purchasing && ((actor.IsAdmin&&status=="Submitted")||(Owner(r)&&Editable(r))))
            {
                StartForm(); Hidden("version",Val("version",I(r,"Version"))); Field("notes","Review / cancellation note",Val("notes",""),"text","maxlength='255'");
                if(actor.IsAdmin&&status=="Submitted"){if(!Owner(r))Button("Approve","Approve RF",false,true);Button("Return","Return for revision",true,true);}
                if(Owner(r)&&Editable(r))Button("Cancel","Cancel RF",true,true);EndForm();
            }
            Add("</section><h2>Products & quantities</h2>");Table(Flow.Lines(Id),null,"ItemId");Add("<h2>Activity history</h2>");Table(Flow.History(Id));
            var po=Flow.Orders().Rows.Cast<DataRow>().FirstOrDefault(x=>I(x,"RfId")==Id);if(po!=null){Add("<h2>Linked purchase order</h2>");Link("podetail&id="+I(po,"PoId"),S(po,"PoNumber"));Table(Flow.Receipts(I(po,"PoId")));}
        }
        private void RfEdit()
        {
            DataRow r=Id==0?null:Rf();if(r!=null&&!Editable(r))throw new UnauthorizedAccessException("This RF is locked or cannot be edited by you.");
            Heading(r==null?"New requisition":"Edit "+S(r,"RfNumber"),"RF number is generated automatically. Select products by entering a positive quantity.");
            var lines=r==null?new Dictionary<int,int>():Flow.Lines(Id).Rows.Cast<DataRow>().ToDictionary(x=>I(x,"ItemId"),x=>I(x,"Quantity"));
            Add("<section class='card'>");StartForm();Hidden("version",Val("version",r==null?0:I(r,"Version")));
            if(r==null)Hidden("operation",IssueOperation("newrf",""));
            if(r==null)Select("kind","Request type",Options("Purchase","StockIssue","Replenishment"),Val("kind","Purchase"));else Add("<p>Request type: "+H(S(r,"RequestKind"))+"</p>");
            Field("reason","Purpose / reason",Val("reason",r==null?"":S(r,"Reason")),"text","required maxlength='255'");
            Add("<p class='muted'>Enter zero to remove a product. Use search to find a product; hidden rows remain part of the form.</p><div class='tablecard'><label>Find product<input type='search' data-search></label><div class='scroll'><table><thead><tr><th>Product</th><th>On hand</th><th>Requested quantity</th></tr></thead><tbody>");
            foreach(DataRow p in Flow.Products().Rows){int id=I(p,"ItemId");string key="qty_"+id;Add("<tr><td>"+H(S(p,"ItemName"))+"</td><td>"+I(p,"CurrentStockQty")+"</td><td><input aria-label='Quantity for "+H(S(p,"ItemName"))+"' name='"+key+"' type='number' min='0' step='1' value='"+H(Val(key,lines.ContainsKey(id)?lines[id]:0))+"'></td></tr>");}
            Add("</tbody></table></div></div><div class='actions'>"); if(r==null||S(r,"Status")=="Draft")Button("save","Save draft",true);Button("submit",r==null?"Submit RF":"Save / resubmit",false);Link(r==null?"rf":"rfdetail&id="+Id,"Cancel");Add("</div>");EndForm();Add("</section>");
        }
        private void PoEdit()
        {
            RequireAdmin();var r=Rf(true);if(S(r,"Status")!="Approved")throw new InvalidOperationException("Only an approved RF can be ordered.");
            Heading("Create purchase order",S(r,"RfNumber")+" · Quantities are carried over automatically"); Add("<section class='card'>");StartForm();Hidden("version",Val("version",I(r,"Version")));
            Select("supplier","Supplier",new[]{new KeyValuePair<string,string>("","Select supplier")}.Concat(Flow.Suppliers().Rows.Cast<DataRow>().Select(s=>new KeyValuePair<string,string>(S(s,"SupplierId"),S(s,"SupplierName")))),Val("supplier",""));
            Add("<div class='scroll'><table data-cost-table><thead><tr><th>Product</th><th>Quantity</th><th>Unit cost (PHP)</th></tr></thead><tbody>");
            foreach(DataRow l in Flow.Lines(Id).Rows.Cast<DataRow>().Where(l=>I(l,"QuantityToOrder")>0)){string key="cost_"+I(l,"ItemId");Add("<tr><td>"+H(S(l,"ItemName"))+"</td><td data-qty='"+I(l,"QuantityToOrder")+"'>"+I(l,"QuantityToOrder")+"</td><td><input required aria-label='Unit cost for "+H(S(l,"ItemName"))+"' type='number' min='0' step='0.01' name='"+key+"' value='"+H(Val(key,S(l,"DefaultUnitCost")))+"'></td></tr>");}
            Add("</tbody></table></div><p class='total'>Total: PHP <strong data-total>0.00</strong></p>");Button("createpo","Create and issue PO",false,true);Link("purchasing","Cancel");EndForm();Add("</section>");
        }
        private void Orders() { Heading("Purchase orders","Monitor delivery and receive outstanding quantities");PurchaseNav();Table(Flow.Orders(),r=>RowLink("podetail&id="+I(r,"PoId"),"View PO"),"PoId","RfId","Version"); }
        private void PoDetail()
        {
            var r=Po();Heading(S(r,"PoNumber"),S(r,"RfNumber")+" · "+S(r,"SupplierName")+" · "+S(r,"Status"));PurchaseNav();
            if(actor.IsAdmin&&S(r,"Status")=="Ordered"){StartForm();Hidden("version",Val("version",I(r,"Version")));Button("dispatch","Mark in transit",true,true);EndForm();}
            if(Receivable(r))Link("receive&id="+Id,"Receive / inspect",true);Add("<h2>Ordered quantities</h2>");Table(Flow.OrderLines(Id),null,"ItemId");Add("<h2>Delivery and receipt history</h2>");Table(Flow.Receipts(Id));
        }
        private void ReceiveView()
        {
            var r=Po();if(!Receivable(r))throw new InvalidOperationException("This order is not open for receiving.");Heading("Receive / inspect",S(r,"PoNumber")+" · "+S(r,"RfNumber"));Add("<section class='card'><p>Enter inspected accepted and rejected quantities. Rejections require a reason. Over-delivery requires an Admin and a reason.</p>");StartForm();Hidden("version",Val("version",I(r,"Version")));string op=IssueOperation("receipt",Guid.NewGuid().ToString());Hidden("operation",op);
            Add("<div class='scroll'><table><thead><tr><th>Product</th><th>Remaining</th><th>Accepted</th><th>Rejected</th><th>Variance reason</th></tr></thead><tbody>");
            foreach(DataRow l in Flow.OrderLines(Id).Rows){string id=S(l,"ItemId");Add("<tr><td>"+H(S(l,"ItemName"))+"</td><td>"+I(l,"Remaining")+"</td>");foreach(string prefix in new[]{"accepted_","rejected_"})Add("<td><input type='number' min='0' step='1' required aria-label='"+H(prefix+S(l,"ItemName"))+"' name='"+prefix+id+"' value='"+H(Val(prefix+id,0))+"'></td>");Add("<td><input maxlength='255' aria-label='Reason for "+H(S(l,"ItemName"))+"' name='why_"+id+"' value='"+H(Val("why_"+id,""))+"'></td></tr>");}
            Add("</tbody></table></div><label class='check'><input type='checkbox' required name='confirmed' value='yes'> I confirm physical inspection.</label>");Button("receive","Post inspected receipt",false,true);Link("podetail&id="+Id,"Cancel");EndForm();Add("</section>");
        }
        private void ProcurementPost()
        {
            int version=N(F("version"));string action=F("action");var xml=new XElement("Lines");
            if(view=="rfedit")
            {
                var r=Id==0?null:Rf();if(r!=null&&!Editable(r))throw new UnauthorizedAccessException("This RF is locked.");
                if(action!="save"&&action!="submit")throw new ArgumentException("Invalid RF action.");
                if(action=="save"&&r!=null&&S(r,"Status")!="Draft")throw new ArgumentException("Only drafts can be saved without submission.");
                if(r==null)RequireOperation("newrf");
                if(string.IsNullOrWhiteSpace(F("reason"))||F("reason").Length>255)throw new ArgumentException("Enter the purpose or reason.");
                foreach(DataRow p in Flow.Products().Rows){int id=I(p,"ItemId");string text=F("qty_"+id);int quantity=text==""?0:N(text);if(quantity>0)xml.Add(new XElement("Line",new XAttribute("ItemId",id),new XAttribute("Quantity",quantity)));}
                if(!xml.HasElements)throw new ArgumentException("Add at least one inventory product.");
                string kind=r==null?F("kind"):S(r,"RequestKind");if(!new[]{"Purchase","StockIssue","Replenishment"}.Contains(kind))throw new ArgumentException("Invalid request type.");
                int rf=Flow.Save(Id,version,F("reason").Trim(),xml,action=="submit",kind);if(r==null)FinishOperation();Go("rfdetail&id="+rf,"RF2-"+rf+" saved.");return;
            }
            if(view=="rfdetail")
            {
                var r=Rf();if(!new[]{"Approve","Return","Cancel"}.Contains(action))throw new ArgumentException("Invalid review action.");
                if(action=="Approve"&&(!actor.IsAdmin||Owner(r)||S(r,"Status")!="Submitted"))throw new UnauthorizedAccessException("A different administrator must approve a submitted RF.");
                if(action=="Return"&&(!actor.IsAdmin||S(r,"Status")!="Submitted"))throw new UnauthorizedAccessException("Only an Admin can return a submitted RF.");
                if(action=="Return"&&string.IsNullOrWhiteSpace(F("notes")))throw new ArgumentException("Enter a return-for-revision note.");
                if(action=="Cancel"&&(!Owner(r)||!Editable(r)))throw new UnauthorizedAccessException("Only the owner can cancel an editable RF.");
                Flow.Transition(Id,version,action,F("notes"));Go("rfdetail&id="+Id,"Requisition updated.");return;
            }
            if(view=="poedit")
            {
                RequireAdmin();if(action!="createpo"||S(Rf(true),"Status")!="Approved")throw new InvalidOperationException("RF is not available for ordering.");
                foreach(DataRow l in Flow.Lines(Id).Rows.Cast<DataRow>().Where(l=>I(l,"QuantityToOrder")>0)){int id=I(l,"ItemId");xml.Add(new XElement("Line",new XAttribute("ItemId",id),new XAttribute("UnitCost",Money(F("cost_"+id)).ToString(CultureInfo.InvariantCulture))));}
                int po=Flow.CreatePo(Id,version,N(F("supplier"),1),xml);Go("podetail&id="+po,"PO2-"+po+" created and issued.");return;
            }
            if(view=="podetail") { RequireAdmin();if(action!="dispatch"||S(Po(),"Status")!="Ordered")throw new InvalidOperationException("Order is not available for dispatch.");Flow.Dispatch(Id,version);Go("podetail&id="+Id,"Order marked in transit.");return; }
            if(view=="receive")
            {
                if(action!="receive"||F("confirmed")!="yes")throw new ArgumentException("Confirm physical inspection.");
                // The existing SQL token handles replay, including a fully received order.
                Po();Guid token=Guid.Parse(RequireOperation("receipt").Reference);
                foreach(DataRow l in Flow.OrderLines(Id).Rows){string id=S(l,"ItemId");int a=N(F("accepted_"+id)),b=N(F("rejected_"+id));string why=F("why_"+id).Trim();if(a==0&&b==0)continue;if(why.Length>255||(b>0&&why.Length==0))throw new ArgumentException("Rejected quantities require a reason of at most 255 characters.");
                    // SQL validates remaining quantities under lock and performs idempotency before version checks.
                    xml.Add(new XElement("Line",new XAttribute("ItemId",id),new XAttribute("Accepted",a),new XAttribute("Rejected",b),new XAttribute("Reason",why)));}
                if(!xml.HasElements)throw new ArgumentException("Enter accepted or rejected quantities for at least one product.");int receipt=Flow.Receive(Id,version,token,xml);FinishOperation();Go("podetail&id="+Id,"Receipt RCV2-"+receipt+" posted (delivery DLV2-"+receipt+").");return;
            }
            throw new ArgumentException("Unknown procurement action.");
        }
    }
}
