using System;
using System.Collections.Generic;
using System.Data;
using System.Data.SqlClient;
using System.Linq;

namespace SolemateInventoryApp
{
    public sealed class NotificationEntry
    {
        public int NotificationId { get; set; }
        public string Title { get; set; }
        public string Message { get; set; }
        public string Category { get; set; }
        public string ReferenceNumber { get; set; }
        public int? ItemId { get; set; }
        public int? PerformedById { get; set; }
        public bool IsRead { get; set; }
        public DateTime CreatedAt { get; set; }
        public string StatusLabel => IsRead ? "Read" : "Unread";
    }

    public static class NotificationService
    {
        public static void CreateNotification(
            string title,
            string message,
            string category,
            string referenceNumber = null,
            int? itemId = null,
            int? performedById = null)
        {
            if (string.IsNullOrWhiteSpace(title) || string.IsNullOrWhiteSpace(message))
                return;

            using (var db = DbHelper.CreateContext())
            {
                bool openedHere = db.Connection.State != ConnectionState.Open;
                if (openedHere) db.Connection.Open();

                try
                {
                    using (var cmd = (SqlCommand)db.Connection.CreateCommand())
                    {
                        cmd.CommandText = @"
INSERT INTO dbo.Notifications
    (Title, Message, Category, ReferenceNumber, ItemId, PerformedById, IsRead, CreatedAt)
VALUES
    (@Title, @Message, @Category, @ReferenceNumber, @ItemId, @PerformedById, 0, GETDATE());";

                        cmd.Parameters.Add("@Title", SqlDbType.NVarChar, 140).Value = title.Trim();
                        cmd.Parameters.Add("@Message", SqlDbType.NVarChar, 500).Value = message.Trim();
                        cmd.Parameters.Add("@Category", SqlDbType.NVarChar, 40).Value =
                            string.IsNullOrWhiteSpace(category) ? "General" : category.Trim();
                        cmd.Parameters.Add("@ReferenceNumber", SqlDbType.NVarChar, 60).Value =
                            (object)referenceNumber ?? DBNull.Value;
                        cmd.Parameters.Add("@ItemId", SqlDbType.Int).Value =
                            itemId.HasValue ? (object)itemId.Value : DBNull.Value;
                        cmd.Parameters.Add("@PerformedById", SqlDbType.Int).Value =
                            performedById.HasValue ? (object)performedById.Value : DBNull.Value;

                        cmd.ExecuteNonQuery();
                    }
                }
                finally
                {
                    if (openedHere && db.Connection.State == ConnectionState.Open)
                        db.Connection.Close();
                }
            }
        }

        public static int GetUnreadCount()
        {
            using (var db = DbHelper.CreateContext())
            {
                bool openedHere = db.Connection.State != ConnectionState.Open;
                if (openedHere) db.Connection.Open();

                try
                {
                    using (var cmd = (SqlCommand)db.Connection.CreateCommand())
                    {
                        cmd.CommandText = "SELECT COUNT(1) FROM dbo.Notifications WHERE IsRead = 0;";
                        object scalar = cmd.ExecuteScalar();
                        return scalar == null || scalar == DBNull.Value ? 0 : Convert.ToInt32(scalar);
                    }
                }
                finally
                {
                    if (openedHere && db.Connection.State == ConnectionState.Open)
                        db.Connection.Close();
                }
            }
        }

        public static List<NotificationEntry> GetNotifications(bool unreadOnly = false)
        {
            var list = new List<NotificationEntry>();

            using (var db = DbHelper.CreateContext())
            {
                bool openedHere = db.Connection.State != ConnectionState.Open;
                if (openedHere) db.Connection.Open();

                try
                {
                    using (var cmd = (SqlCommand)db.Connection.CreateCommand())
                    {
                        cmd.CommandText = unreadOnly
                            ? @"SELECT NotificationId, Title, Message, Category, ReferenceNumber, ItemId, PerformedById, IsRead, CreatedAt
                                FROM dbo.Notifications
                                WHERE IsRead = 0
                                ORDER BY CreatedAt DESC, NotificationId DESC;"
                            : @"SELECT NotificationId, Title, Message, Category, ReferenceNumber, ItemId, PerformedById, IsRead, CreatedAt
                                FROM dbo.Notifications
                                ORDER BY IsRead ASC, CreatedAt DESC, NotificationId DESC;";

                        using (var reader = cmd.ExecuteReader())
                        {
                            int ordId = reader.GetOrdinal("NotificationId");
                            int ordTitle = reader.GetOrdinal("Title");
                            int ordMsg = reader.GetOrdinal("Message");
                            int ordCat = reader.GetOrdinal("Category");
                            int ordRef = reader.GetOrdinal("ReferenceNumber");
                            int ordItem = reader.GetOrdinal("ItemId");
                            int ordEmp = reader.GetOrdinal("PerformedById");
                            int ordRead = reader.GetOrdinal("IsRead");
                            int ordCreated = reader.GetOrdinal("CreatedAt");

                            while (reader.Read())
                            {
                                list.Add(new NotificationEntry
                                {
                                    NotificationId = reader.GetInt32(ordId),
                                    Title = reader.GetString(ordTitle),
                                    Message = reader.GetString(ordMsg),
                                    Category = reader.GetString(ordCat),
                                    ReferenceNumber = reader.IsDBNull(ordRef) ? null : reader.GetString(ordRef),
                                    ItemId = reader.IsDBNull(ordItem) ? (int?)null : reader.GetInt32(ordItem),
                                    PerformedById = reader.IsDBNull(ordEmp) ? (int?)null : reader.GetInt32(ordEmp),
                                    IsRead = reader.GetBoolean(ordRead),
                                    CreatedAt = reader.GetDateTime(ordCreated)
                                });
                            }
                        }
                    }
                }
                finally
                {
                    if (openedHere && db.Connection.State == ConnectionState.Open)
                        db.Connection.Close();
                }
            }

            return list;
        }

        public static void MarkAsRead(int notificationId)
        {
            if (notificationId <= 0) return;

            using (var db = DbHelper.CreateContext())
            {
                bool openedHere = db.Connection.State != ConnectionState.Open;
                if (openedHere) db.Connection.Open();

                try
                {
                    using (var cmd = (SqlCommand)db.Connection.CreateCommand())
                    {
                        cmd.CommandText = "UPDATE dbo.Notifications SET IsRead = 1 WHERE NotificationId = @Id;";
                        cmd.Parameters.Add("@Id", SqlDbType.Int).Value = notificationId;
                        cmd.ExecuteNonQuery();
                    }
                }
                finally
                {
                    if (openedHere && db.Connection.State == ConnectionState.Open)
                        db.Connection.Close();
                }
            }
        }

        public static void MarkAllAsRead()
        {
            using (var db = DbHelper.CreateContext())
            {
                bool openedHere = db.Connection.State != ConnectionState.Open;
                if (openedHere) db.Connection.Open();

                try
                {
                    using (var cmd = (SqlCommand)db.Connection.CreateCommand())
                    {
                        cmd.CommandText = "UPDATE dbo.Notifications SET IsRead = 1 WHERE IsRead = 0;";
                        cmd.ExecuteNonQuery();
                    }
                }
                finally
                {
                    if (openedHere && db.Connection.State == ConnectionState.Open)
                        db.Connection.Close();
                }
            }
        }
    }
}