using System;
using System.Data;
using System.Data.SqlClient;
using System.Linq;

namespace SolemateSystem
{
    public static partial class Database
    {
        public static DataTable GetManagedSuppliers(SessionUser user)
        {
            using (var db = new SolemateDataContext(global::SolemateShared.SharedDatabase.ConnectionString))
            {
                RequireRole(db, user, "Admin");
                return ToTable(db.Suppliers.OrderBy(s => s.SupplierName).Select(s => new
                { s.SupplierId, s.SupplierName, s.Address, s.ContactInfo }).ToList());
            }
        }

        private static Supplier RequireUnchangedSupplier(SolemateDataContext db, Supplier original)
        {
            if (original == null || original.SupplierId <= 0) throw new InvalidOperationException("Select a supplier first.");
            var supplier = db.Suppliers.SingleOrDefault(s => s.SupplierId == original.SupplierId);
            if (supplier == null) throw new InvalidOperationException("This supplier no longer exists. Refresh the list.");
            if (supplier.SupplierName != original.SupplierName || (supplier.Address ?? "") != (original.Address ?? "") ||
                (supplier.ContactInfo ?? "") != (original.ContactInfo ?? ""))
                throw new InvalidOperationException("Another user changed this supplier. Refresh and try again.");
            return supplier;
        }

        private static string SupplierDescription(Supplier s)
        { return s.SupplierName + " / " + (s.Address ?? "") + " / " + (s.ContactInfo ?? ""); }

        private static void LogSupplier(SolemateDataContext db, SessionUser user, string description)
        {
            // The existing workflow log has a bounded description column; retain the action and ID first.
            var at = DateTime.Now;
            for (int offset = 0; offset < description.Length; offset += 470)
            {
                string part = description.Substring(offset, Math.Min(470, description.Length - offset));
                db.SolemateWorkflowLogs.InsertOnSubmit(new SolemateWorkflowLog { ModuleName = "Supplier Management",
                    PerformedById = user.EmployeeId, Description = (offset == 0 ? "" : "Continued: ") + part, CreatedAt = at });
            }
        }

        public static void SaveManagedSupplier(SessionUser user, Supplier original, string name, string address, string contact)
        {
            name = (name ?? "").Trim(); address = (address ?? "").Trim(); contact = (contact ?? "").Trim();
            if (name.Length == 0 || name.Length > 120) throw new ArgumentException("Enter a supplier name (1–120 characters).");
            if (address.Length > 255 || contact.Length > 120) throw new ArgumentException("Address allows 255 characters; contact allows 120.");
            Transaction(db =>
            {
                RequireRole(db, user, "Admin");
                int id = original == null ? 0 : original.SupplierId;
                if (db.Suppliers.Any(s => s.SupplierId != id && s.SupplierName == name))
                    throw new InvalidOperationException("A supplier with that name already exists.");
                var supplier = original == null ? new Supplier() : RequireUnchangedSupplier(db, original);
                string before = original == null ? null : SupplierDescription(supplier);
                supplier.SupplierName = name; supplier.Address = address.Length == 0 ? null : address;
                supplier.ContactInfo = contact.Length == 0 ? null : contact;
                if (original == null) db.Suppliers.InsertOnSubmit(supplier);
                db.SubmitChanges();
                LogSupplier(db, user, (original == null ? "Created supplier #" : "Edited supplier #") + supplier.SupplierId +
                    ": " + (before == null ? "" : before + " -> ") + SupplierDescription(supplier));
            });
        }

        public static void DeleteManagedSupplier(SessionUser user, Supplier original)
        {
            try
            {
                Transaction(db =>
                {
                    RequireRole(db, user, "Admin");
                    var supplier = RequireUnchangedSupplier(db, original);
                    bool linked = db.ExecuteQuery<int>(@"SELECT CASE WHEN
                        EXISTS(SELECT 1 FROM dbo.PurchaseOrders WHERE SupplierId={0}) OR
                        EXISTS(SELECT 1 FROM dbo.Deliveries WHERE SupplierId={0}) OR
                        EXISTS(SELECT 1 FROM dbo.PurchaseEstimates WHERE SupplierId={0}) OR
                        EXISTS(SELECT 1 FROM dbo.RfPurchaseOrders WHERE SupplierId={0})
                        THEN 1 ELSE 0 END", supplier.SupplierId).Single() == 1;
                    if (linked) throw new InvalidOperationException("Cannot delete a supplier linked to purchase orders, estimates or deliveries. Historical records must be preserved.");
                    LogSupplier(db, user, "Deleted supplier #" + supplier.SupplierId + ": " + SupplierDescription(supplier));
                    db.Suppliers.DeleteOnSubmit(supplier);
                });
            }
            catch (SqlException ex) when (ex.Number == 547)
            { throw new InvalidOperationException("This supplier is linked to other records and cannot be deleted.", ex); }
        }
    }
}
