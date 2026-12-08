using System;
using System.Collections.Generic;
using System.Configuration;
using System.Data;
using System.Data.SqlClient;
using System.Globalization;
using System.Linq;
using System.Text;
using System.Web;
using System.Web.Security;
using System.Web.UI;
using SolemateSystem;
using SolematePurchasing.Data;

namespace SolemateWeb
{
    // Web presentation only. Existing data-layer operations own and dispose their contexts.
    public partial class WorkspacePage : Page
    {
        private readonly StringBuilder body = new StringBuilder();
        private SessionUser actor;
        private string view, error, notice;
        private bool redirected;
        private RfWorkflow Flow { get { return new RfWorkflow(actor.EmployeeId); } }
        private string Csrf { get { return (string)(Session["csrf"] ?? (Session["csrf"] = Guid.NewGuid().ToString("N") + Guid.NewGuid().ToString("N"))); } }
        private bool Posted { get { return Request.HttpMethod == "POST"; } }
        private string Q(string key) { return Request.QueryString[key] ?? ""; }
        private string F(string key) { return Request.Form[key] ?? ""; }
        private static string H(object value) { return HttpUtility.HtmlEncode(Convert.ToString(value, CultureInfo.InvariantCulture) ?? ""); }
        private static int N(string value, int min = 0) { int n; if (!int.TryParse(value, NumberStyles.Integer, CultureInfo.InvariantCulture, out n) || n < min) throw new ArgumentException("Enter a valid whole number (minimum " + min + ")."); return n; }
        private static decimal Money(string value) { decimal n; if (!decimal.TryParse(value, NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out n) || n < 0 || n > 9999999999.99m || decimal.Round(n, 2) != n) throw new ArgumentException("Enter a valid nonnegative unit cost with up to two decimals."); return n; }
        private int Id { get { return N(Q("id") == "" ? "0" : Q("id")); } }
        private static int I(DataRow r,string name) { return Convert.ToInt32(r[name]); }
        private static string S(DataRow r,string name) { return Convert.ToString(r[name], CultureInfo.InvariantCulture); }
        private void RequireAdmin() { if (actor == null || !actor.IsAdmin) throw new UnauthorizedAccessException("Administrator access is required."); }
        private void Go(string next, string message = "") { Session["notice"] = message; redirected = true; Response.Redirect(ResolveUrl("~/Default.aspx") + "?view=" + next, false); Context.ApplicationInstance.CompleteRequest(); }
        private SessionUser CurrentActor()
        {
            int id;
            if (!Request.IsAuthenticated || !int.TryParse(User.Identity.Name, out id)) return null;
            using (var db = new SolemateDataContext())
            {
                return (from e in db.Employees join a in db.SolemateAccounts on e.EmployeeId equals a.EmployeeId
                        where e.EmployeeId == id && e.IsActive && (e.RoleName == "Admin" || e.RoleName == "Staff")
                        select new SessionUser { EmployeeId=e.EmployeeId, FullName=e.FullName, Role=e.RoleName, Username=a.Username }).SingleOrDefault();
            }
        }
        protected override void OnLoad(EventArgs e)
        {
            base.OnLoad(e);
            Response.Cache.SetCacheability(HttpCacheability.NoCache); Response.Cache.SetNoStore();
            view = Q("view"); if (view == "") view = "dashboard";
            try
            {
                actor = CurrentActor();
                if (actor == null && view != "login") { Go("login"); return; }
                if (actor != null && view == "login") { Go("dashboard"); return; }
                if (Posted)
                {
                    if (!string.Equals(F("csrf"), Csrf, StringComparison.Ordinal)) throw new UnauthorizedAccessException("This form expired. Refresh the page and try again.");
                    if (view == "login")
                    {
                        Database.TestConnection();
                        if (ConfigurationManager.AppSettings["InitializeDemoAccounts"] == "true") Database.InitializeAccounts();
                        var user = Database.Login(F("username"), F("password"));
                        if (user == null) throw new ArgumentException("Invalid username or password.");
                        Session.Clear(); FormsAuthentication.SetAuthCookie(user.EmployeeId.ToString(CultureInfo.InvariantCulture), false); Go("dashboard"); return;
                    }
                    if (F("action") == "logout") { FormsAuthentication.SignOut(); Session.Clear(); Session.Abandon(); Go("login"); return; }
                    HandlePost(); if (redirected) return;
                }
                notice = Session["notice"] as string; Session.Remove("notice");
            }
            catch (Exception ex) { error = Friendly(ex); }
            if (redirected) return;
            try { BuildPage(); }
            catch (Exception ex) { body.Clear(); error = Friendly(ex); if(actor == null) { view="login"; LoginView(); } else { Add("<p>Unable to load this page. Return to the dashboard or refresh.</p>"); Link("dashboard", "Dashboard"); } }
        }
        private string Friendly(Exception ex)
        {
            var sql = ex as SqlException;
            if (sql != null && sql.Number >= 50000) return sql.Message;
            if (ex is ArgumentException || ex is InvalidOperationException || ex is UnauthorizedAccessException || (ex.GetType()==typeof(Exception) && ex.InnerException==null)) return ex.Message;
            System.Diagnostics.Trace.TraceError(ex.ToString());
            return "The operation could not be completed. Check the database connection and transaction history before retrying.";
        }
        private void BuildPage()
        {
            if (actor == null || view == "login") { view="login"; LoginView(); return; }
            switch(view)
            {
                case "dashboard": Dashboard(); break;
                case "inventory": Inventory(); break;
                case "stockin": case "stockout": StockForm(); break;
                case "movements": Movements(); break;
                case "notifications": Notifications(); break;
                case "alerts": InventoryNotifications(); break;
                case "history": RequireAdmin(); Heading("Workflow history", "Administrative and workflow activity"); Table(Database.GetWorkflowLogs(actor)); break;
                case "rf": RfList(false); break;
                case "rfdetail": RfDetail(); break;
                case "rfedit": RfEdit(); break;
                case "purchasing": RfList(true); break;
                case "poedit": PoEdit(); break;
                case "orders": Orders(); break;
                case "podetail": PoDetail(); break;
                case "receive": ReceiveView(); break;
                case "receipts": Heading("Receiving history", "Posted delivery and receipt references"); PurchaseNav(); Table(Flow.Receipts(0)); break;
                case "master": RequireAdmin(); Master(); break;
                case "itemedit": RequireAdmin(); ItemEdit(); break;
                case "supplieredit": RequireAdmin(); SupplierEdit(); break;
                case "users": RequireAdmin(); Users(); break;
                case "useredit": RequireAdmin(); UserEdit(); break;
                default: throw new ArgumentException("Unknown page.");
            }
        }
        private void HandlePost()
        {
            switch(view)
            {
                case "inventory": case "stockin": case "stockout": case "alerts": InventoryPost(); break;
                case "rfdetail": case "rfedit": case "poedit": case "podetail": case "receive": ProcurementPost(); break;
                case "itemedit": case "supplieredit": case "useredit": RequireAdmin(); MasterPost(); break;
                default: throw new ArgumentException("Invalid operation.");
            }
        }
        // Bind automatic references to the session and operation. No client-selected document numbers.
        private sealed class WebOperation { public int Actor; public int Id; public string Kind; public string Reference; }
        private Dictionary<string,WebOperation> Operations()
        {
            var map=Session["web-operations"] as Dictionary<string,WebOperation>;
            if(map==null){map=new Dictionary<string,WebOperation>();Session["web-operations"]=map;}return map;
        }
        private string IssueOperation(string kind,string reference)
        {
            var map=Operations();string posted=F("operation");WebOperation existing;
            if(Posted&&map.TryGetValue(posted,out existing)&&existing.Actor==actor.EmployeeId&&existing.Id==Id&&existing.Kind==kind)return posted;
            if(map.Count>=64)map.Remove(map.Keys.First());string token=Guid.NewGuid().ToString("N");map[token]=new WebOperation{Actor=actor.EmployeeId,Id=Id,Kind=kind,Reference=reference};return token;
        }
        private string OperationReference(string token){return Operations()[token].Reference;}
        private WebOperation RequireOperation(string kind)
        {
            WebOperation op;if(!Operations().TryGetValue(F("operation"),out op)||op.Actor!=actor.EmployeeId||op.Id!=Id||op.Kind!=kind)throw new InvalidOperationException("This form expired or was already submitted. Reopen it and check your records.");return op;
        }
        private void FinishOperation(){Operations().Remove(F("operation"));}
        private void Add(string html) { body.Append(html); }
        private string Url(string target) { return H(ResolveUrl("~/Default.aspx") + "?view=" + target); }
        private void Link(string target,string text, bool primary=false) { Add("<a class='button"+(primary?" primary":"")+"' href='"+Url(target)+"'>"+H(text)+"</a> "); }
        private void Heading(string title,string subtitle) { Add("<header class='heading'><h1>"+H(title)+"</h1><p>"+H(subtitle)+"</p></header>"); }
        private void StartForm() { Add("<form method='post' action='"+Url(view+(Id>0?"&id="+Id:""))+"'>"); Hidden("csrf",Csrf); }
        private void EndForm() { Add("</form>"); }
        private void Hidden(string name,object value) { Add("<input type='hidden' name='"+H(name)+"' value='"+H(value)+"'>"); }
        private void Button(string action,string label,bool secondary=false,bool confirm=false) { Add("<button class='button"+(secondary?"":" primary")+"' name='action' value='"+H(action)+"'"+(confirm?" data-confirm='Confirm this operation?'":"")+">"+H(label)+"</button> "); }
        private void Field(string name,string label,object value,string type="text",string extra="") { Add("<label>"+H(label)+"<input name='"+H(name)+"' type='"+H(type)+"' value='"+H(value)+"' "+extra+"></label>"); }
        private string Val(string name,object fallback) { return Posted && Request.Form[name]!=null ? F(name) : Convert.ToString(fallback,CultureInfo.InvariantCulture); }
        private void Select(string name,string label,IEnumerable<KeyValuePair<string,string>> options,string value) { Add("<label>"+H(label)+"<select name='"+H(name)+"'>"); foreach(var opt in options) Add("<option value='"+H(opt.Key)+"'"+(opt.Key==value?" selected":"")+">"+H(opt.Value)+"</option>"); Add("</select></label>"); }
        private static IEnumerable<KeyValuePair<string,string>> Options(params string[] values) { return values.Select(v=>new KeyValuePair<string,string>(v,v)); }
        private void Table(DataTable data, Func<DataRow,string> action=null, params string[] hidden)
        {
            var cols=data.Columns.Cast<DataColumn>().Where(c=>!hidden.Contains(c.ColumnName)).ToArray();
            Add("<section class='card tablecard'><div class='filters'><label>Search records<input type='search' data-search placeholder='Search this table'></label>");
            foreach(var c in cols.Where(c=>new[]{"Status","RestockStatus","RequestKind","TransactionType","Role","StatusLabel"}.Contains(c.ColumnName)))
            {
                Add("<label>"+H(c.ColumnName=="RequestKind"?"Request type":c.ColumnName=="TransactionType"?"Movement":c.ColumnName=="Role"?"Role":"Status")+"<select data-filter-col='"+Array.IndexOf(cols,c)+"'><option value=''>All</option>");
                foreach(var value in data.Rows.Cast<DataRow>().Select(r=>S(r,c.ColumnName)).Distinct().OrderBy(v=>v))Add("<option value='"+H(value)+"'>"+H(value)+"</option>");Add("</select></label>");
            }
            Add("<span data-count>"+data.Rows.Count+" records</span></div><div class='scroll'><table><thead><tr>");
            foreach(var c in cols) Add("<th><button type='button' data-sort>"+H(System.Text.RegularExpressions.Regex.Replace(c.ColumnName,"(?<=[a-z])(?=[A-Z])"," "))+"</button></th>");
            if(action!=null) Add("<th>Action</th>"); Add("</tr></thead><tbody>");
            foreach(DataRow r in data.Rows) { Add("<tr>"); foreach(var c in cols) { string value=S(r,c.ColumnName); bool status=c.ColumnName.IndexOf("status",StringComparison.OrdinalIgnoreCase)>=0; Add("<td>"+(status?"<span class='status' data-status='"+H(value)+"'>":"")+H(value)+(status?"</span>":"")+"</td>"); } if(action!=null)Add("<td>"+action(r)+"</td>"); Add("</tr>"); }
            Add("</tbody></table></div></section>");
        }
        private string RowLink(string target,string label) { return "<a href='"+Url(target)+"'>"+H(label)+"</a>"; }
        private void LoginView()
        {
            // Match the original FrmLogin layout without changing the login POST contract.
            Add("<section class='login-window' aria-labelledby='login-title'>");
            Add("<div class='login-brand'><div class='login-brand-name'>SOLEMATE</div><div class='login-brand-heading'>Management<br>System</div><p>A centralized platform for managing business operations efficiently.</p></div>");
            Add("<div class='login-content'><h1 id='login-title'>Welcome back!</h1><p class='login-subtitle'>Sign in to your Solemate account.</p>");
            if (!string.IsNullOrEmpty(error)) Add("<div class='error' role='alert'>" + H(error) + "</div>");
            if (!string.IsNullOrEmpty(notice)) Add("<div class='notice' role='status'>" + H(notice) + "</div>");
            StartForm();
            Field("username", "Username", Val("username", ""), "text", "required maxlength='50' autocomplete='username'");
            Field("password", "Password", "", "password", "required autocomplete='current-password' id='login-password'");
            Add("<label class='login-show'><input type='checkbox' data-show-password aria-controls='login-password'> Show password</label>");
            Button("login", "SIGN IN");
            // Browser tabs cannot reliably close themselves; clear the form with a fresh GET instead.
            Add("<a class='button login-clear' href='" + Url("login") + "'>CLEAR</a>");
            EndForm();
            Add("<p class='login-footer'>Authorized personnel only</p></div></section>");
        }
        private void Dashboard() { Heading("Dashboard","Welcome, "+actor.FullName); var rf=Flow.Requests(false); var inv=Database.GetInventory(); Add("<div class='metrics'>"); Metric("Requisitions",rf.Rows.Count); Metric("Awaiting approval",rf.Rows.Cast<DataRow>().Count(r=>S(r,"Status")=="Submitted")); if(actor.IsAdmin){Metric("Inventory products",inv.Count);Metric("Open procurement",rf.Rows.Cast<DataRow>().Count(r=>new[]{"Approved","Ordered","PartiallyReceived","ReceivedPendingIssue"}.Contains(S(r,"Status"))));} else {Metric("For revision",rf.Rows.Cast<DataRow>().Count(r=>S(r,"Status")=="Returned"));Metric("Approved / fulfilled",rf.Rows.Cast<DataRow>().Count(r=>new[]{"Approved","Ordered","PartiallyReceived","ReceivedPendingIssue","Received","Fulfilled"}.Contains(S(r,"Status"))));} Add("</div>"); Link("rfedit","+ New RF",true); Link("inventory","Inventory"); Link("purchasing","Purchasing"); Add("<h2>Recent requisitions</h2>"); Table(rf,r=>RowLink("rfdetail&id="+I(r,"RfId"),"View"),"RfId","RequesterId","Version"); }
        private void Metric(string label,int number) { Add("<div class='card metric'><span>"+H(label)+"</span><strong>"+number+"</strong></div>"); }
        protected override void Render(HtmlTextWriter writer)
        {
            if(redirected) return;
            writer.Write("<!doctype html><html lang='en'><head><meta charset='utf-8'><meta name='viewport' content='width=device-width,initial-scale=1'><title>Solemate Management</title><link rel='stylesheet' href='"+H(ResolveUrl("~/Content/site.css"))+"'></head><body><div class='shell'>");
            if(actor!=null && view!="login") { writer.Write("<aside><div class='brand'>SOLEMATE <small>Management system</small></div><nav>"); foreach(var v in new[]{"dashboard","rf","inventory","purchasing","notifications"}) writer.Write(RowLink(v,v=="rf"?"Requisitions":CultureInfo.InvariantCulture.TextInfo.ToTitleCase(v))); if(actor.IsAdmin)foreach(var v in new[]{"master","users","history"}) writer.Write(RowLink(v,v=="master"?"Master Data":v=="users"?"User Management":"Workflow History")); writer.Write("</nav><div class='account'>"+H(actor.FullName)+"<small>"+H(actor.Role)+"</small><form method='post' action='"+Url("dashboard")+"'><input type='hidden' name='csrf' value='"+H(Csrf)+"'><button name='action' value='logout'>Sign out</button></form></div></aside>"); }
            if (view == "login")
                writer.Write("<main class='login-page'>" + body + "</main>");
            else
                writer.Write("<main>"+(string.IsNullOrEmpty(error)?"":"<div class='error' role='alert'>"+H(error)+"</div>")+(string.IsNullOrEmpty(notice)?"":"<div class='notice' role='status'>"+H(notice)+"</div>")+body+"</main>");
            writer.Write("</div><script src='"+H(ResolveUrl("~/Scripts/site.js"))+"'></script></body></html>");
        }
    }
}
