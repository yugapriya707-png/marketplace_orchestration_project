# E-Commerce Marketplace, Inventory & Distributed Order Orchestration

## Project Overview

A MySQL 8.0+ marketplace database project that models multiple sellers,
customers, products, warehouses, inventory, promotions, carts, orders,
payments, shipments, returns, seller settlements, and high-volume
order-line ingestion.

## Technology Stack

-   MySQL 8.0+
-   MySQL Workbench
-   Database: `marketplace_db`
-   Character set: `utf8mb4`
-   Storage engine: InnoDB

## Main Modules

1.  Seller and Customer Management
2.  Product and SKU Catalogue
3.  Warehouse and Inventory Management
4.  Stock Ledger and Stock Reservation
5.  Promotions and Discount Validation
6.  Shopping Cart Management
7.  Order Lifecycle and Status Transitions
8.  Payment Processing and Retry Queue
9.  Shipment and Shipment-Line Tracking
10. Returns and Refunds
11. Seller Settlement and Commission Calculation
12. Bulk Order-Line Staging and Loading
13. Catalog Cache and Cache Invalidation
14. Order History, Exception Logging, and Test Results

## Key Database Objects

Core tables include `seller`, `customer`, `product`, `sku`, `warehouse`,
`stock`, `stock_ledger`, `promotion`, `cart`, `cart_item`,
`order_transition`, `order_hdr`, `order_line`, `payment`, `retry_queue`,
`shipment`, `shipment_line`, `return_hdr`, `settlement_run`,
`settlement`, `stg_order_line`, `catalog_cache`, `cache_state`,
`order_history`, `exception_log`, and `test_result`.

The script uses stored procedures and triggers for order processing,
stock reservation, payment retry handling, batch loading, settlement,
and validation.

## Key Features

-   Stock availability is tracked separately from reserved stock.
-   Order status changes are checked against an allowed transition
    table.
-   Inventory rules help prevent overselling.
-   Payment retries are represented through a retry queue.
-   Returns and refunds are tracked against orders.
-   Seller settlements calculate gross sales, refunds, commission, and
    payout.
-   Staged order-line batches support row validation and exception
    logging.
-   Catalog cache state can be marked stale when product pricing
    changes.
-   Audit/history and test-result tables support traceability.

## Setup and Execution

1.  Start MySQL Server and open MySQL Workbench.
2.  Connect to your MySQL instance.
3.  Open `marketplace_orchestration_project.sql`.
4.  Review the script.
5.  Execute the full script with the lightning-bolt button.
6.  Check Action Output and refresh Schemas.
7.  Confirm that `marketplace_db` has been created.

The script header notes that it drops and rebuilds `marketplace_db`. It
also performs a large staged order-line batch and may take around 20--60
seconds depending on the computer and MySQL configuration.

> **Warning:** Re-running the script drops and recreates the database,
> deleting existing data in `marketplace_db`. Back up anything important
> first.

## Optional Concurrency Demonstration

The SQL script includes an optional two-session stock-reservation race
demonstration. Follow the exact session instructions printed in the SQL
script after the initial run; use the order IDs returned by that script.

## Verification

Inspect the main objects and test outcomes:

``` sql
USE marketplace_db;

SHOW TABLES;
SELECT * FROM seller;
SELECT * FROM stock;
SELECT * FROM order_hdr;
SELECT * FROM payment;
SELECT * FROM settlement;
SELECT * FROM exception_log;
SELECT * FROM test_result;
```

## Scope

This is a learning/demo implementation of marketplace database
workflows. The payment gateway is simulated; do not connect it to real
payment credentials or treat the sample data as live transactions.
Production use would need application-layer security, real
payment-provider integration, stronger operational monitoring, and
deployment-specific testing.
