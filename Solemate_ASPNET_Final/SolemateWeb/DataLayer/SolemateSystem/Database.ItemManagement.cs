using System;
using System.Data;
using System.Data.SqlClient;
using System.Linq;
using System.Globalization;

namespace SolemateSystem
{
    public static partial class Database
    {
        public static DataTable GetManagedItems(SessionUser user)
        {
            using (var db = new SolemateDataContext(global::SolemateShared.SharedDatabase.ConnectionString))
            {
                RequireRole(db, user, "Admin");
                return ToTable(db.Items.OrderBy(i => i.ItemName).Select(i => new
                {
                    i.ItemId, i.ItemName, i.UnitOfMeasure, i.DefaultUnitCost,
                    i.RestockThreshold, i.CurrentStockQty,
                    Status = i.CurrentStockQty == 0 ? "Out of stock" :
                        i.CurrentStockQty <= i.RestockThreshold ? "Low stock" : "In stock"
                }).ToList());
            }
        }

        private static bool ItemHasReferences(SolemateDataContext db, int id)
        {
            // Includes current RF documents as well as preserved historical records.
            // All these foreign keys are non-cascading in the existing schema.
            return db.ExecuteQuery<int>(@"SELECT CASE WHEN
                EXISTS(SELECT 1 FROM dbo.RequisitionItems WHERE ItemId={0}) OR
                EXISTS(SELECT 1 FROM dbo.PurchaseOrderItems WHERE ItemId={0}) OR
                EXISTS(SELECT 1 FROM dbo.DeliveryItems WHERE ItemId={0}) OR
                EXISTS(SELECT 1 FROM dbo.InventoryTransactions WHERE ItemId={0}) OR
                EXISTS(SELECT 1 FROM dbo.Notifications WHERE ItemId={0}) OR
                EXISTS(SELECT 1 FROM dbo.PurchaseEstimates WHERE ItemId={0}) OR
                EXISTS(SELECT 1 FROM dbo.SolemateRestocks WHERE ItemId={0}) OR
                EXISTS(SELECT 1 FROM dbo.RfLines WHERE ItemId={0}) OR
                EXISTS(SELECT 1 FROM dbo.RfPurchaseLines WHERE ItemId={0}) OR
                EXISTS(SELECT 1 FROM dbo.RfReceiptLines WHERE ItemId={0})
                THEN 1 ELSE 0 END", id).Single() == 1;
        }

        private static string ItemDescription(Item item)
        {
            return string.Format(CultureInfo.InvariantCulture, "{0} / {1} / cost {2:F2} / reorder {3}",
                item.ItemName, item.UnitOfMeasure, item.DefaultUnitCost, item.RestockThreshold);
        }

        private static void LogItem(SolemateDataContext db, SessionUser user, string description)
        {
            db.SolemateWorkflowLogs.InsertOnSubmit(new SolemateWorkflowLog
            {
                ModuleName = "Item Management", PerformedById = user.EmployeeId,
                Description = description, CreatedAt = DateTime.Now
            });
        }

        // The original item is a detached snapshot from the grid, never a tracked entity.
        private static Item RequireUnchangedItem(SolemateDataContext db, Item original)
        {
            if (original == null || original.ItemId <= 0)
                throw new InvalidOperationException("Select an item first.");
            var item = db.Items.SingleOrDefault(i => i.ItemId == original.ItemId);
            if (item == null) throw new InvalidOperationException("The item no longer exists. Refresh the list.");
            if (item.ItemName != original.ItemName || item.UnitOfMeasure != original.UnitOfMeasure ||
                item.DefaultUnitCost != original.DefaultUnitCost || item.RestockThreshold != original.RestockThreshold)
                throw new InvalidOperationException("Another user changed this item. Refresh and try again.");
            return item;
        }

        public static void SaveManagedItem(SessionUser user, Item original, string name,
            string unit, decimal cost, int threshold)
        {
            name = (name ?? "").Trim();
            unit = (unit ?? "").Trim();
            if (name.Length == 0 || name.Length > 120) throw new ArgumentException("Enter an item name (1–120 characters).");
            if (unit.Length == 0 || unit.Length > 20) throw new ArgumentException("Enter a unit of measure (1–20 characters).");
            if (cost < 0 || cost > 9999999999.99m || decimal.Round(cost, 2) != cost)
                throw new ArgumentException("Enter a nonnegative unit cost with at most two decimal places.");
            if (threshold < 0) throw new ArgumentException("Reorder level cannot be negative.");
            try
            {
                Transaction(db =>
                {
                    RequireRole(db, user, "Admin");
                    int id = original == null ? 0 : original.ItemId;
                    if (db.Items.Any(i => i.ItemId != id && i.ItemName == name))
                        throw new InvalidOperationException("An item with that name already exists.");
                    var item = original == null ? new Item { CurrentStockQty = 0 } : RequireUnchangedItem(db, original);
                    if (original != null && item.UnitOfMeasure != unit &&
                        (item.CurrentStockQty != 0 || ItemHasReferences(db, id)))
                        throw new InvalidOperationException("The unit of measure cannot change after an item has stock or linked records.");
                    string before = original == null ? null : ItemDescription(item);
                    item.ItemName = name;
                    item.UnitOfMeasure = unit;
                    item.DefaultUnitCost = cost;
                    item.RestockThreshold = threshold;
                    if (original == null) db.Items.InsertOnSubmit(item);
                    db.SubmitChanges();
                    LogItem(db, user, (original == null ? "Created item #" : "Edited item #") + item.ItemId +
                        (before == null ? ": " : ": " + before + " -> ") + ItemDescription(item));
                });
            }
            catch (SqlException ex) when (ex.Number == 2601 || ex.Number == 2627)
            {
                throw new InvalidOperationException("An item with that name already exists.", ex);
            }
        }

        public static void DeleteManagedItem(SessionUser user, Item original)
        {
            try
            {
                Transaction(db =>
                {
                    RequireRole(db, user, "Admin");
                    var item = RequireUnchangedItem(db, original);
                    if (item.CurrentStockQty != 0)
                        throw new InvalidOperationException("Cannot delete an item with stock on hand. Use the authorized stock movement workflow.");
                    if (ItemHasReferences(db, item.ItemId))
                        throw new InvalidOperationException("Cannot delete an item linked to requisitions, orders, receipts, notifications or inventory history.");
                    LogItem(db, user, "Deleted item #" + item.ItemId + ": " + ItemDescription(item));
                    db.Items.DeleteOnSubmit(item);
                });
            }
            catch (SqlException ex) when (ex.Number == 547)
            {
                throw new InvalidOperationException("This item is linked to other records and cannot be deleted.", ex);
            }
        }
    }
}
