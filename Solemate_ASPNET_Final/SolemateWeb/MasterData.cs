using System;
using System.Data;
using System.Linq;
using System.Collections.Generic;
using SolemateSystem;

namespace SolemateWeb
{
    public partial class WorkspacePage
    {
        private void Master()
        {
            bool suppliers=Q("tab")=="suppliers";Heading("Master data","Manage inventory products and purchasing suppliers");Link("master","Items");Link("master&tab=suppliers","Suppliers");Link(suppliers?"supplieredit":"itemedit",suppliers?"+ Add supplier":"+ Add item",true);
            if(suppliers)Table(Database.GetManagedSuppliers(actor),r=>RowLink("supplieredit&id="+I(r,"SupplierId"),"Edit / delete"));else Table(Database.GetManagedItems(actor),r=>RowLink("itemedit&id="+I(r,"ItemId"),"Edit / delete"));
        }
        // Detached original records are stored per form in the current browser's session, not trusted from POST fields.
        private sealed class Snapshot { public int Id; public int Actor; public string Kind; public object Value; }
        private string SnapshotToken(string kind,int id,object value)
        {
            if(Posted&&F("snapshot")!="")return F("snapshot");
            var map=Session["master-snapshots"] as Dictionary<string,Snapshot>??new Dictionary<string,Snapshot>();if(map.Count>=32)map.Remove(map.Keys.First());string token=Guid.NewGuid().ToString("N");map[token]=new Snapshot{Id=id,Actor=actor.EmployeeId,Kind=kind,Value=value};Session["master-snapshots"]=map;return token;
        }
        private T Original<T>(string kind) where T:class
        {
            var map=Session["master-snapshots"] as Dictionary<string,Snapshot>;Snapshot snap;
            if(map==null||!map.TryGetValue(F("snapshot"),out snap)||snap.Id!=Id||snap.Actor!=actor.EmployeeId||snap.Kind!=kind)throw new InvalidOperationException("This editor expired. Reopen the record before saving.");return snap.Value as T;
        }
        private void ConsumeSnapshot(){var map=Session["master-snapshots"] as Dictionary<string,Snapshot>;if(map!=null)map.Remove(F("snapshot"));}
        private void ItemEdit()
        {
            Item item=null;if(Id>0){var r=Row(Database.GetManagedItems(actor),"ItemId",Id);item=new Item{ItemId=Id,ItemName=S(r,"ItemName"),UnitOfMeasure=S(r,"UnitOfMeasure"),DefaultUnitCost=Convert.ToDecimal(r["DefaultUnitCost"]),RestockThreshold=I(r,"RestockThreshold"),CurrentStockQty=I(r,"CurrentStockQty")};}
            Heading(item==null?"Add item":"Edit item",item==null?"New products start at zero stock.":"Stock is read-only. Use inventory movements to adjust it.");Add("<section class='card narrow'>");StartForm();Hidden("snapshot",SnapshotToken("item",Id,item));Field("name","Item name",Val("name",item==null?"":item.ItemName),"text","required maxlength='120'");Field("unit","Unit of measure",Val("unit",item==null?"Piece":item.UnitOfMeasure),"text","required maxlength='20'");Field("cost","Default unit cost (PHP)",Val("cost",item==null?0m:item.DefaultUnitCost),"number","required min='0' step='0.01'");Field("threshold","Reorder level",Val("threshold",item==null?0:item.RestockThreshold),"number","required min='0' step='1'");Add("<p>Current stock: "+(item==null?0:item.CurrentStockQty)+"</p>");Button("save","Save item");if(item!=null&&item.CurrentStockQty==0)Button("delete","Delete item",true,true);Link("master","Cancel");EndForm();Add("</section>");
        }
        private void SupplierEdit()
        {
            Supplier supplier=null;if(Id>0){var r=Row(Database.GetManagedSuppliers(actor),"SupplierId",Id);supplier=new Supplier{SupplierId=Id,SupplierName=S(r,"SupplierName"),Address=S(r,"Address"),ContactInfo=S(r,"ContactInfo")};}
            Heading(supplier==null?"Add supplier":"Edit supplier","Suppliers are shared with purchasing. Linked suppliers cannot be deleted.");Add("<section class='card narrow'>");StartForm();Hidden("snapshot",SnapshotToken("supplier",Id,supplier));Field("name","Supplier name",Val("name",supplier==null?"":supplier.SupplierName),"text","required maxlength='120'");Field("address","Address",Val("address",supplier==null?"":supplier.Address),"text","maxlength='255'");Field("contact","Contact information",Val("contact",supplier==null?"":supplier.ContactInfo),"text","maxlength='120'");Button("save","Save supplier");if(supplier!=null)Button("delete","Delete supplier",true,true);Link("master&tab=suppliers","Cancel");EndForm();Add("</section>");
        }
        private void Users(){Heading("User management","Manage existing Admin and Staff accounts");Link("useredit","+ Add user",true);Table(Database.GetUsers(actor),r=>RowLink("useredit&id="+I(r,"ID"),"Manage"));}
        private void UserEdit()
        {
            DataRow r=Id==0?null:Row(Database.GetUsers(actor),"ID",Id);Heading(r==null?"Add user":"Manage user","Existing account roles and password rules apply.");Add("<section class='card narrow'>");StartForm();Field("name","Full name",Val("name",r==null?"":S(r,"Name")),"text","required maxlength='120'");Field("username","Username",Val("username",r==null?"":S(r,"Username")),"text","required maxlength='50'");Select("role","Role",Options("Staff","Admin"),Val("role",r==null?"Staff":S(r,"Role")));if(r==null){Field("password","Password (minimum 8 characters)","","password","required minlength='8' maxlength='128' autocomplete='new-password'");Field("confirmPassword","Confirm password","","password","required autocomplete='new-password'");}Button("save",r==null?"Create user":"Save user");EndForm();if(r!=null){StartForm();Field("password","New password (minimum 8 characters)","","password","required minlength='8' maxlength='128' autocomplete='new-password'");Field("confirmPassword","Confirm new password","","password","required autocomplete='new-password'");Button("password","Reset password",true,true);EndForm();StartForm();Button(Convert.ToBoolean(r["Active"])?"deactivate":"activate",Convert.ToBoolean(r["Active"])?"Deactivate account":"Activate account",true,true);Button("delete","Delete / deactivate account",true,true);EndForm();}Link("users","Back to users");Add("</section>");
        }
        private void MasterPost()
        {
            string action=F("action");if(view=="itemedit"){var original=Original<Item>("item");if(action=="save")Database.SaveManagedItem(actor,original,F("name"),F("unit"),Money(F("cost")),N(F("threshold")));else if(action=="delete"&&Id>0)Database.DeleteManagedItem(actor,original);else throw new ArgumentException("Invalid item operation.");ConsumeSnapshot();Go("master","Item record updated.");return;}
            if(view=="supplieredit"){var original=Original<Supplier>("supplier");if(action=="save")Database.SaveManagedSupplier(actor,original,F("name"),F("address"),F("contact"));else if(action=="delete"&&Id>0)Database.DeleteManagedSupplier(actor,original);else throw new ArgumentException("Invalid supplier operation.");ConsumeSnapshot();Go("master&tab=suppliers","Supplier record updated.");return;}
            if(view=="useredit") {if((action=="password"||(action=="save"&&Id==0))&&F("password")!=F("confirmPassword"))throw new ArgumentException("Passwords do not match.");if(action=="save"){if(Id==0)Database.CreateAccount(actor,F("name"),F("username"),F("password"),F("role"));else Database.UpdateAccount(actor,Id,F("name"),F("username"),F("role"));}else if(Id>0&&action=="password")Database.ResetAccountPassword(actor,Id,F("password"));else if(Id>0&&(action=="activate"||action=="deactivate"))Database.SetAccountStatus(actor,Id,action=="activate");else if(Id>0&&action=="delete")Database.DeleteAccount(actor,Id);else throw new ArgumentException("Invalid account operation.");Go("users","Account updated.");}
        }
    }
}
