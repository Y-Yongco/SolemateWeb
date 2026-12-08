-- Run ONLY for a fresh SolemateDB, using sqlcmd -b from this directory.
-- In SSMS use Query > SQLCMD Mode and set the working directory/absolute :r paths if required.
:ON ERROR EXIT
:r "SolemateDB (RUN THIS FIRST).sql"
:r "Notifications.sql"
:r "Requisition.sql"
:r "Add1.sql"
:r "Add2.sql"
:r "Purchasing.sql"
:r "Delivery.sql"
:r "08_SharedWorkflow.sql"

:r "10_RF_Workflow.sql"
