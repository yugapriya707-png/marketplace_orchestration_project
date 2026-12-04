/* =====================================================================
   PROJECT 04 : E-COMMERCE MARKETPLACE, INVENTORY & DISTRIBUTED ORDER
                ORCHESTRATION
   Platform   : MySQL 8.0+ (MySQL Workbench)          Type : SINGLE FILE
   ---------------------------------------------------------------------
   ORACLE PL/SQL  ->  MYSQL MAPPING
     PKG_xxx packages ............... stored procedures named pkg_xxx_<action>
     Associative-array stock map .... MEMORY temporary table stock_map (key = sku_id)
     BULK COLLECT ... LIMIT ......... loop that processes N rows/orders per chunk
     FORALL SAVE EXCEPTIONS ......... set-based validation: bad rows -> exception_log,
                                      good rows still load
     Compound trigger (aggregate) ... BEFORE/AFTER triggers + @bulk_load switch
     Autonomous error logger ........ ROLLBACK, log the error, COMMIT
     Pipelined settlement report .... procedure that returns rows
     DBMS_SCHEDULER retry jobs ...... CREATE EVENT + retry_queue table
     Secure dynamic search .......... PREPARE/EXECUTE, allow-listed ORDER BY, bound values
     RESULT_CACHE ................... catalog_cache table + trigger that marks it stale
   HOW TO RUN : MySQL Workbench -> File > Open SQL Script -> lightning bolt
                (Execute All). Takes about 20-60 seconds (100K-row batch).
                Safe to re-run: drops and rebuilds database marketplace_db.
   TWO-SESSION RACE DEMO (optional, after the script has run):
     The last result tab tells you two order ids (X and Y) that both want the
     LAST unit of SKU LAST-01. Open two query tabs on marketplace_db:
       Tab 1:  CALL pkg_stock_reservation_reserve_order(X, 10, @s); SELECT @s;
       Tab 2 (within 10 sec):  CALL pkg_stock_reservation_reserve_order(Y, 0, @s); SELECT @s;
     Result: exactly one tab succeeds, the other says "Insufficient stock".
   ===================================================================== */
SET SQL_SAFE_UPDATES = 0;
SET NAMES utf8mb4 COLLATE utf8mb4_0900_ai_ci;
SET SESSION cte_max_recursion_depth = 200000;
DROP DATABASE IF EXISTS marketplace_db;
CREATE DATABASE marketplace_db CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci;
USE marketplace_db;

/* ============================ 1. TABLES ============================ */
CREATE TABLE seller (
  seller_id INT AUTO_INCREMENT PRIMARY KEY,
  name VARCHAR(60) NOT NULL,
  commission_pct DECIMAL(5,2) NOT NULL CHECK (commission_pct BETWEEN 0 AND 50),
  status VARCHAR(10) NOT NULL DEFAULT 'ACTIVE'
) ENGINE=InnoDB;

CREATE TABLE customer (
  customer_id INT AUTO_INCREMENT PRIMARY KEY,
  name VARCHAR(60) NOT NULL, email VARCHAR(100) NOT NULL UNIQUE
) ENGINE=InnoDB;

CREATE TABLE product (
  product_id INT AUTO_INCREMENT PRIMARY KEY,
  seller_id INT NOT NULL, name VARCHAR(80) NOT NULL, category VARCHAR(30) NOT NULL,
  CONSTRAINT fk_pr_sl FOREIGN KEY (seller_id) REFERENCES seller(seller_id)
) ENGINE=InnoDB;

CREATE TABLE sku (
  sku_id INT AUTO_INCREMENT PRIMARY KEY,
  product_id INT NOT NULL, sku_code VARCHAR(20) NOT NULL UNIQUE,
  price DECIMAL(12,2) NOT NULL CHECK (price > 0),
  CONSTRAINT fk_sku_pr FOREIGN KEY (product_id) REFERENCES product(product_id)
) ENGINE=InnoDB;

CREATE TABLE warehouse (
  warehouse_id INT AUTO_INCREMENT PRIMARY KEY,
  name VARCHAR(40) NOT NULL, city VARCHAR(40) NOT NULL
) ENGINE=InnoDB;

/* on_hand = physical units, reserved = promised to open orders.  Available = on_hand - reserved.
   The CHECK is the last line of defence: stock can never be oversold. */
CREATE TABLE stock (
  sku_id INT NOT NULL, warehouse_id INT NOT NULL,
  on_hand INT NOT NULL DEFAULT 0, reserved INT NOT NULL DEFAULT 0,
  PRIMARY KEY (sku_id, warehouse_id),
  CONSTRAINT ck_stock CHECK (on_hand >= 0 AND reserved >= 0 AND reserved <= on_hand),
  CONSTRAINT fk_st_sku FOREIGN KEY (sku_id) REFERENCES sku(sku_id),
  CONSTRAINT fk_st_wh  FOREIGN KEY (warehouse_id) REFERENCES warehouse(warehouse_id)
) ENGINE=InnoDB;

CREATE TABLE stock_ledger (
  ledger_id BIGINT AUTO_INCREMENT PRIMARY KEY,
  sku_id INT NOT NULL, warehouse_id INT NOT NULL,
  change_type VARCHAR(10) NOT NULL,            /* RECEIPT RESERVE RELEASE SHIP RETURN */
  qty INT NOT NULL, ref_type VARCHAR(10), ref_id BIGINT,
  created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
  KEY ix_sl (sku_id, warehouse_id, change_type)
) ENGINE=InnoDB;

CREATE TABLE promotion (
  promo_id INT AUTO_INCREMENT PRIMARY KEY,
  code VARCHAR(20) NOT NULL UNIQUE, discount_pct DECIMAL(5,2) NOT NULL,
  min_order DECIMAL(12,2) NOT NULL DEFAULT 0,
  valid_from DATE NOT NULL, valid_to DATE NOT NULL,
  max_uses INT NULL, used_count INT NOT NULL DEFAULT 0, active TINYINT(1) NOT NULL DEFAULT 1
) ENGINE=InnoDB;

CREATE TABLE cart (
  cart_id INT AUTO_INCREMENT PRIMARY KEY,
  customer_id INT NOT NULL, status VARCHAR(12) NOT NULL DEFAULT 'OPEN',
  CONSTRAINT fk_ct_cu FOREIGN KEY (customer_id) REFERENCES customer(customer_id)
) ENGINE=InnoDB;

CREATE TABLE cart_item (
  cart_id INT NOT NULL, sku_id INT NOT NULL, qty INT NOT NULL CHECK (qty > 0),
  PRIMARY KEY (cart_id, sku_id),
  CONSTRAINT fk_ci_ct FOREIGN KEY (cart_id) REFERENCES cart(cart_id),
  CONSTRAINT fk_ci_sk FOREIGN KEY (sku_id)  REFERENCES sku(sku_id)
) ENGINE=InnoDB;

/* the order state machine is DATA: a trigger checks every status change against this table */
CREATE TABLE order_transition (
  from_status VARCHAR(20) NOT NULL, to_status VARCHAR(20) NOT NULL,
  PRIMARY KEY (from_status, to_status)
) ENGINE=InnoDB;

CREATE TABLE order_hdr (
  order_id INT AUTO_INCREMENT PRIMARY KEY,
  customer_id INT NOT NULL, promo_code VARCHAR(20) NULL,
  status VARCHAR(20) NOT NULL DEFAULT 'NEW',
  subtotal DECIMAL(14,2) NOT NULL DEFAULT 0, discount DECIMAL(14,2) NOT NULL DEFAULT 0,
  total DECIMAL(14,2) NOT NULL DEFAULT 0, refunded_amount DECIMAL(14,2) NOT NULL DEFAULT 0,
  reserve_expires_at DATETIME NULL, cancel_reason VARCHAR(60) NULL,
  idempotency_key VARCHAR(40) NOT NULL UNIQUE,
  created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
  updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  KEY ix_oh_status (status, reserve_expires_at),
  CONSTRAINT ck_oh_refund CHECK (refunded_amount <= total),
  CONSTRAINT fk_oh_cu FOREIGN KEY (customer_id) REFERENCES customer(customer_id)
) ENGINE=InnoDB;

CREATE TABLE order_line (
  line_id BIGINT AUTO_INCREMENT PRIMARY KEY,
  order_id INT NOT NULL, sku_id INT NOT NULL, seller_id INT NOT NULL, warehouse_id INT NULL,
  qty INT NOT NULL CHECK (qty > 0),
  unit_price DECIMAL(12,2) NOT NULL, line_net DECIMAL(14,2) NOT NULL,   /* after promotion */
  shipped_qty INT NOT NULL DEFAULT 0, returned_qty INT NOT NULL DEFAULT 0,
  cancelled_qty INT NOT NULL DEFAULT 0,
  settled_shipped_qty INT NOT NULL DEFAULT 0, settled_returned_qty INT NOT NULL DEFAULT 0,
  KEY ix_ol_order (order_id), KEY ix_ol_seller (seller_id),
  CONSTRAINT ck_ol CHECK (shipped_qty + cancelled_qty <= qty AND returned_qty <= shipped_qty),
  CONSTRAINT fk_ol_oh FOREIGN KEY (order_id) REFERENCES order_hdr(order_id),
  CONSTRAINT fk_ol_sk FOREIGN KEY (sku_id)   REFERENCES sku(sku_id)
) ENGINE=InnoDB;

CREATE TABLE payment (
  payment_id INT AUTO_INCREMENT PRIMARY KEY,
  order_id INT NOT NULL, idem_key VARCHAR(40) NOT NULL UNIQUE,   /* idempotency key */
  amount DECIMAL(14,2) NOT NULL, status VARCHAR(12) NOT NULL,    /* PENDING CAPTURED FAILED REFUNDED */
  attempts INT NOT NULL DEFAULT 1, last_error VARCHAR(200) NULL,
  created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
  updated_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
  CONSTRAINT fk_pm_oh FOREIGN KEY (order_id) REFERENCES order_hdr(order_id)
) ENGINE=InnoDB;

CREATE TABLE retry_queue (
  job_id BIGINT AUTO_INCREMENT PRIMARY KEY,
  job_type VARCHAR(12) NOT NULL, ref_id INT NOT NULL,
  status VARCHAR(10) NOT NULL DEFAULT 'PENDING',                /* PENDING DONE DEAD */
  attempts INT NOT NULL DEFAULT 0,
  next_attempt_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
  last_error VARCHAR(200) NULL, created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
  UNIQUE KEY uq_rq (job_type, ref_id),                          /* one job per payment: no duplicates */
  KEY ix_rq (status, next_attempt_at)
) ENGINE=InnoDB;

CREATE TABLE gateway_sim (id TINYINT PRIMARY KEY, gw_mode VARCHAR(10) NOT NULL) ENGINE=InnoDB;  /* OK TIMEOUT DECLINE */

CREATE TABLE shipment (
  shipment_id INT AUTO_INCREMENT PRIMARY KEY,
  order_id INT NOT NULL, seller_id INT NOT NULL, shipped_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
  CONSTRAINT fk_sh_oh FOREIGN KEY (order_id) REFERENCES order_hdr(order_id)
) ENGINE=InnoDB;

CREATE TABLE shipment_line (
  shipment_id INT NOT NULL, line_id BIGINT NOT NULL, qty INT NOT NULL,
  PRIMARY KEY (shipment_id, line_id),
  CONSTRAINT fk_sl_sh FOREIGN KEY (shipment_id) REFERENCES shipment(shipment_id)
) ENGINE=InnoDB;

CREATE TABLE return_hdr (
  return_id INT AUTO_INCREMENT PRIMARY KEY,
  order_id INT NOT NULL, line_id BIGINT NULL, qty INT NULL,
  refund_amount DECIMAL(14,2) NOT NULL, kind VARCHAR(8) NOT NULL,   /* PARTIAL or FULL */
  idem_key VARCHAR(40) NOT NULL UNIQUE, created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
  CONSTRAINT fk_rt_oh FOREIGN KEY (order_id) REFERENCES order_hdr(order_id)
) ENGINE=InnoDB;

CREATE TABLE settlement_run (
  run_id INT AUTO_INCREMENT PRIMARY KEY,
  run_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP, sellers INT NOT NULL DEFAULT 0
) ENGINE=InnoDB;

CREATE TABLE settlement (
  settlement_id INT AUTO_INCREMENT PRIMARY KEY,
  run_id INT NOT NULL, seller_id INT NOT NULL,
  gross DECIMAL(14,2) NOT NULL, refunds DECIMAL(14,2) NOT NULL, net_sales DECIMAL(14,2) NOT NULL,
  commission DECIMAL(14,2) NOT NULL, payout DECIMAL(14,2) NOT NULL,
  CONSTRAINT fk_se_run FOREIGN KEY (run_id) REFERENCES settlement_run(run_id),
  CONSTRAINT fk_se_sl  FOREIGN KEY (seller_id) REFERENCES seller(seller_id)
) ENGINE=InnoDB;

CREATE TABLE stg_order_line (                     /* the 100K-row batch lands here first */
  stg_id BIGINT AUTO_INCREMENT PRIMARY KEY,
  batch_id INT NOT NULL, ext_order_ref VARCHAR(20) NOT NULL,
  customer_id INT NULL, sku_id INT NOT NULL, qty INT NOT NULL,
  status VARCHAR(8) NOT NULL DEFAULT 'NEW',     /* NEW LOADED ERROR */
  err VARCHAR(100) NULL, logged TINYINT NOT NULL DEFAULT 0,
  KEY ix_stg (batch_id, status, stg_id)
) ENGINE=InnoDB;

CREATE TABLE catalog_cache (                      /* result cache for stable reference data */
  sku_id INT PRIMARY KEY, sku_code VARCHAR(20), product_name VARCHAR(80), category VARCHAR(30),
  seller_name VARCHAR(60), price DECIMAL(12,2), refreshed_at DATETIME
) ENGINE=InnoDB;
CREATE TABLE cache_state (id TINYINT PRIMARY KEY, stale TINYINT NOT NULL) ENGINE=InnoDB;

CREATE TABLE order_history (
  history_id BIGINT AUTO_INCREMENT PRIMARY KEY,
  order_id INT NOT NULL, event_name VARCHAR(30) NOT NULL,
  old_status VARCHAR(20), new_status VARCHAR(20), details VARCHAR(300),
  logged_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP, KEY ix_hist (order_id)
) ENGINE=InnoDB;

CREATE TABLE exception_log (
  exc_id BIGINT AUTO_INCREMENT PRIMARY KEY,
  source_name VARCHAR(60) NOT NULL, ref_id BIGINT, error_no INT, error_msg VARCHAR(500),
  logged_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
) ENGINE=InnoDB;

CREATE TABLE test_result (
  test_id INT AUTO_INCREMENT PRIMARY KEY, scenario VARCHAR(120), outcome VARCHAR(400)
) ENGINE=InnoDB;

/* ========================= 2. REFERENCE DATA ======================== */
INSERT INTO seller(name, commission_pct) VALUES
 ('Alpha Electronics',10.00),('Beta Fashion',12.00),('Gamma Home',8.00);
INSERT INTO customer(name, email) VALUES
 ('Arun','arun@mail.com'),('Meena','meena@mail.com'),('Ravi','ravi@mail.com'),
 ('Divya','divya@mail.com'),('Kiran','kiran@mail.com'),('Sneha','sneha@mail.com');
INSERT INTO product(seller_id, name, category) VALUES
 (1,'Alpha Phone','ELECTRONICS'),(1,'Alpha Earbuds','ELECTRONICS'),
 (2,'Beta Jacket','FASHION'),(3,'Gamma Lamp','HOME'),(3,'Gamma Chair','HOME'),
 (2,'Beta Shoes','FASHION'),(3,'Rare Collectible','HOME'),(1,'Limited Watch','ELECTRONICS');
INSERT INTO sku(product_id, sku_code, price) VALUES
 (1,'PHN-128',500.00),(1,'PHN-256',600.00),(2,'EAR-01',100.00),
 (3,'JKT-M',80.00),(3,'JKT-L',80.00),(4,'LMP-01',40.00),(5,'CHR-01',120.00),
 (6,'SHO-42',60.00),(7,'RARE-01',250.00),(8,'LAST-01',300.00);
INSERT INTO warehouse(name, city) VALUES ('Main Warehouse','Chennai'),('Second Warehouse','Mumbai');
INSERT INTO stock(sku_id, warehouse_id, on_hand) SELECT sku_id, 1, 12000 FROM sku WHERE sku_id <= 8;
INSERT INTO stock(sku_id, warehouse_id, on_hand) SELECT sku_id, 2, 20    FROM sku WHERE sku_id <= 8;
INSERT INTO stock(sku_id, warehouse_id, on_hand) VALUES (9,1,3),(9,2,2),(10,1,1);
INSERT INTO stock_ledger(sku_id, warehouse_id, change_type, qty, ref_type, ref_id)
SELECT sku_id, warehouse_id, 'RECEIPT', on_hand, 'RECEIPT', 0 FROM stock;
INSERT INTO promotion(code, discount_pct, min_order, valid_from, valid_to, max_uses) VALUES
 ('SAVE10',10.00,500.00,DATE_SUB(CURDATE(),INTERVAL 1 DAY),DATE_ADD(CURDATE(),INTERVAL 365 DAY),NULL),
 ('FIRST20',20.00,0.00,DATE_SUB(CURDATE(),INTERVAL 1 DAY),DATE_ADD(CURDATE(),INTERVAL 365 DAY),1),
 ('OLD5',5.00,0.00,DATE_SUB(CURDATE(),INTERVAL 30 DAY),DATE_SUB(CURDATE(),INTERVAL 1 DAY),NULL);
INSERT INTO order_transition VALUES
 ('NEW','RESERVED'),('NEW','CANCELLED'),('RESERVED','PAID'),('RESERVED','CANCELLED'),
 ('PAID','PARTIALLY_SHIPPED'),('PAID','SHIPPED'),('PAID','REFUNDED'),
 ('PARTIALLY_SHIPPED','SHIPPED'),('PARTIALLY_SHIPPED','REFUNDED'),('SHIPPED','REFUNDED');
INSERT INTO gateway_sim VALUES (1,'OK');
INSERT INTO cache_state VALUES (1,1);

/* ===================== 3. TRIGGERS (aggregate rules) ================ */
DELIMITER $$

/* order state machine: every status change must exist in order_transition */
CREATE TRIGGER trg_order_state_bu BEFORE UPDATE ON order_hdr FOR EACH ROW
BEGIN
  DECLARE v_ok INT DEFAULT 0;
  DECLARE v_text VARCHAR(120);
  IF NEW.status <> OLD.status THEN
    SELECT COUNT(*) INTO v_ok FROM order_transition
     WHERE from_status = OLD.status AND to_status = NEW.status;
    IF v_ok = 0 THEN
      SET v_text = CONCAT('Illegal order status change ', OLD.status, ' -> ', NEW.status);
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_text;
    END IF;
  END IF;
END$$

/* line rules: positive qty, max 50 lines per order (skipped while a bulk load runs; the
   bulk loader recomputes totals itself, like a compound trigger's AFTER STATEMENT section) */
CREATE TRIGGER trg_order_line_bi BEFORE INSERT ON order_line FOR EACH ROW
BEGIN
  DECLARE v_cnt INT DEFAULT 0;
  IF NEW.qty <= 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Line quantity must be positive';
  END IF;
  IF COALESCE(@bulk_load, 0) = 0 THEN
    SELECT COUNT(*) INTO v_cnt FROM order_line WHERE order_id = NEW.order_id;
    IF v_cnt >= 50 THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'An order can have at most 50 lines';
    END IF;
  END IF;
END$$

CREATE TRIGGER trg_order_line_bu BEFORE UPDATE ON order_line FOR EACH ROW
BEGIN
  IF NEW.shipped_qty + NEW.cancelled_qty > NEW.qty THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Shipped + cancelled quantity exceeds ordered quantity';
  END IF;
  IF NEW.returned_qty > NEW.shipped_qty THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Returned quantity exceeds shipped quantity';
  END IF;
END$$

/* never oversell: reserved stock may never exceed on-hand stock */
CREATE TRIGGER trg_stock_bu BEFORE UPDATE ON stock FOR EACH ROW
BEGIN
  IF NEW.reserved > NEW.on_hand THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Oversell blocked: reserved stock would exceed on-hand stock';
  END IF;
END$$

/* result-cache invalidation: a price change marks the catalog cache stale */
CREATE TRIGGER trg_sku_au AFTER UPDATE ON sku FOR EACH ROW
BEGIN
  IF NEW.price <> OLD.price THEN
    UPDATE cache_state SET stale = 1 WHERE id = 1;
  END IF;
END$$

/* ===================== 4. HELPERS ================================== */
CREATE PROCEDURE sp_log_error(IN p_source VARCHAR(60), IN p_ref BIGINT, IN p_errno INT, IN p_msg VARCHAR(500))
BEGIN
  INSERT INTO exception_log(source_name, ref_id, error_no, error_msg) VALUES (p_source, p_ref, p_errno, p_msg);
END$$

CREATE PROCEDURE sp_log_history(IN p_order INT, IN p_event VARCHAR(30), IN p_old VARCHAR(20),
                                IN p_new VARCHAR(20), IN p_details VARCHAR(300))
BEGIN
  INSERT INTO order_history(order_id, event_name, old_status, new_status, details)
  VALUES (p_order, p_event, p_old, p_new, p_details);
END$$

/* test helper: run one statement, record whether the database blocked it */
CREATE PROCEDURE sp_try(IN p_label VARCHAR(120), IN p_sql VARCHAR(1000))
BEGIN
  DECLARE v_msg VARCHAR(500);
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_msg = MESSAGE_TEXT;
    INSERT INTO test_result(scenario, outcome) VALUES (p_label, CONCAT('BLOCKED: ', v_msg));
  END;
  SET @try_sql = p_sql;
  PREPARE s_try FROM @try_sql;
  EXECUTE s_try;
  DEALLOCATE PREPARE s_try;
  INSERT INTO test_result(scenario, outcome) VALUES (p_label, 'NOT BLOCKED (unexpected)');
END$$

/* ----------------------- result cache for reference data ---------- */
CREATE PROCEDURE pkg_catalog_cache_refresh()
BEGIN
  DELETE FROM catalog_cache;
  INSERT INTO catalog_cache(sku_id, sku_code, product_name, category, seller_name, price, refreshed_at)
  SELECT s.sku_id, s.sku_code, p.name, p.category, sl.name, s.price, NOW()
    FROM sku s JOIN product p ON p.product_id = s.product_id JOIN seller sl ON sl.seller_id = p.seller_id;
  UPDATE cache_state SET stale = 0 WHERE id = 1;
END$$

CREATE PROCEDURE sp_cache_ensure()
BEGIN
  DECLARE v_stale TINYINT DEFAULT 1;
  SELECT stale INTO v_stale FROM cache_state WHERE id = 1;
  IF v_stale = 1 THEN
    CALL pkg_catalog_cache_refresh();
  END IF;
END$$

/* ------------------------ PKG_PRODUCT_SEARCH ---------------------- */
/* secure dynamic SQL: ORDER BY column comes from an allow-list, every value is a bound parameter */
CREATE PROCEDURE pkg_product_search_search(IN p_text VARCHAR(40), IN p_category VARCHAR(30),
    IN p_max_price DECIMAL(12,2), IN p_sort VARCHAR(100), IN p_dir VARCHAR(10))
BEGIN
  DECLARE v_col VARCHAR(20) DEFAULT NULL;
  DECLARE v_dir VARCHAR(4) DEFAULT NULL;
  DECLARE v_msg VARCHAR(500);
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_msg = MESSAGE_TEXT;
    SELECT CONCAT('FAILED: ', v_msg) AS error_message;
  END;
  SET v_col = CASE LOWER(p_sort) WHEN 'price' THEN 'c.price' WHEN 'name' THEN 'c.product_name'
                                 WHEN 'available' THEN 'available' WHEN 'sku' THEN 'c.sku_id' ELSE NULL END;
  IF v_col IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Sort column not allowed (use price, name, available or sku)';
  END IF;
  SET v_dir = CASE UPPER(p_dir) WHEN 'ASC' THEN 'ASC' WHEN 'DESC' THEN 'DESC' ELSE NULL END;
  IF v_dir IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Sort direction must be ASC or DESC';
  END IF;
  CALL sp_cache_ensure();
  SET @sql = CONCAT(
    'SELECT c.sku_id, c.sku_code, c.product_name, c.category, c.seller_name, c.price, ',
    '(SELECT COALESCE(SUM(s.on_hand - s.reserved),0) FROM stock s WHERE s.sku_id = c.sku_id) AS available ',
    'FROM catalog_cache c WHERE (? IS NULL OR c.product_name LIKE CONCAT(''%'', ?, ''%'')) ',
    'AND (? IS NULL OR c.category = ?) AND (? IS NULL OR c.price <= ?) ',
    'ORDER BY ', v_col, ' ', v_dir, ', c.sku_id');
  SET @q_text = p_text; SET @q_cat = p_category; SET @q_max = p_max_price;
  PREPARE stmt FROM @sql;
  EXECUTE stmt USING @q_text, @q_text, @q_cat, @q_cat, @q_max, @q_max;
  DEALLOCATE PREPARE stmt;
END$$

/* ---------------------- PKG_ORDER_ENGINE : checkout --------------- */
CREATE PROCEDURE pkg_order_engine_checkout(IN p_customer INT, IN p_cart INT, IN p_promo VARCHAR(20),
    IN p_idem VARCHAR(40), OUT p_order_id INT, OUT p_status VARCHAR(300))
BEGIN
  DECLARE v_errno INT DEFAULT 0;
  DECLARE v_msg VARCHAR(500);
  DECLARE v_prev INT DEFAULT NULL;
  DECLARE v_cstat VARCHAR(12) DEFAULT NULL;
  DECLARE v_sub DECIMAL(14,2) DEFAULT NULL;
  DECLARE v_cnt INT DEFAULT 0;
  DECLARE v_pct DECIMAL(5,2) DEFAULT 0;
  DECLARE v_min DECIMAL(12,2) DEFAULT 0;
  DECLARE v_max INT DEFAULT NULL;
  DECLARE v_used INT DEFAULT 0;
  DECLARE v_found INT DEFAULT 0;
  DECLARE v_total DECIMAL(14,2) DEFAULT 0;
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_errno = MYSQL_ERRNO, v_msg = MESSAGE_TEXT;
    ROLLBACK;
    CALL sp_log_error('CHECKOUT', p_cart, v_errno, v_msg);
    COMMIT;
    SET p_order_id = NULL; SET p_status = CONCAT('FAILED: ', v_msg);
  END;
  SET p_order_id = NULL;
  START TRANSACTION;
  SELECT order_id INTO v_prev FROM order_hdr WHERE idempotency_key = p_idem;
  IF v_prev IS NOT NULL THEN
    COMMIT;
    SET p_order_id = v_prev;
    SET p_status = 'IDEMPOTENT: order already created for this key - nothing changed';
  ELSE
    SELECT status INTO v_cstat FROM cart WHERE cart_id = p_cart AND customer_id = p_customer FOR UPDATE;
    IF v_cstat IS NULL THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Cart not found for this customer';
    END IF;
    IF v_cstat <> 'OPEN' THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Cart is already checked out';
    END IF;
    SELECT SUM(ci.qty * s.price), COUNT(*) INTO v_sub, v_cnt
      FROM cart_item ci JOIN sku s ON s.sku_id = ci.sku_id WHERE ci.cart_id = p_cart;
    IF v_cnt = 0 THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Cart is empty';
    END IF;
    IF p_promo IS NOT NULL THEN
      SELECT discount_pct, min_order, max_uses, used_count, 1
        INTO v_pct, v_min, v_max, v_used, v_found
        FROM promotion
       WHERE code = p_promo AND active = 1 AND CURDATE() BETWEEN valid_from AND valid_to FOR UPDATE;
      IF v_found = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Promotion code is not valid';
      END IF;
      IF v_sub < v_min THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Order total is below the promotion minimum';
      END IF;
      IF v_max IS NOT NULL AND v_used >= v_max THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Promotion usage limit reached';
      END IF;
      UPDATE promotion SET used_count = used_count + 1 WHERE code = p_promo;
    END IF;
    INSERT INTO order_hdr(customer_id, promo_code, status, idempotency_key)
    VALUES (p_customer, p_promo, 'NEW', p_idem);
    SET p_order_id = LAST_INSERT_ID();
    INSERT INTO order_line(order_id, sku_id, seller_id, qty, unit_price, line_net)
    SELECT p_order_id, ci.sku_id, p.seller_id, ci.qty, s.price, ROUND(ci.qty * s.price * (1 - v_pct / 100), 2)
      FROM cart_item ci JOIN sku s ON s.sku_id = ci.sku_id JOIN product p ON p.product_id = s.product_id
     WHERE ci.cart_id = p_cart;
    SELECT SUM(line_net) INTO v_total FROM order_line WHERE order_id = p_order_id;
    UPDATE order_hdr SET subtotal = v_sub, discount = v_sub - v_total, total = v_total WHERE order_id = p_order_id;
    UPDATE cart SET status = 'CHECKED_OUT' WHERE cart_id = p_cart;
    CALL sp_log_history(p_order_id, 'CREATED', NULL, 'NEW', CONCAT('cart ', p_cart, ', total ', v_total));
    COMMIT;
    SET p_status = CONCAT('SUCCESS: order ', p_order_id, ' created, total ', v_total);
  END IF;
END$$

/* ------------------- PKG_STOCK_RESERVATION ------------------------ */
/* internal: reserve every line of one order. Lines are processed in sku order so two
   sessions lock stock rows in the same order. Caller owns the transaction. */
CREATE PROCEDURE sp_reserve_order_core(IN p_order INT)
BEGIN
  DECLARE v_sku INT DEFAULT 0;
  DECLARE v_line BIGINT DEFAULT 0;
  DECLARE v_nline BIGINT;
  DECLARE v_nsku INT;
  DECLARE v_qty INT;
  DECLARE v_wh INT;
  DECLARE v_msg VARCHAR(200);
  lines_loop: LOOP
    SET v_nline = NULL; SET v_wh = NULL;
    SELECT line_id, sku_id, qty INTO v_nline, v_nsku, v_qty FROM order_line
     WHERE order_id = p_order AND (sku_id > v_sku OR (sku_id = v_sku AND line_id > v_line))
     ORDER BY sku_id, line_id LIMIT 1;
    IF v_nline IS NULL THEN LEAVE lines_loop; END IF;
    SET v_sku = v_nsku; SET v_line = v_nline;
    SELECT warehouse_id INTO v_wh FROM stock
     WHERE sku_id = v_nsku AND on_hand - reserved >= v_qty
     ORDER BY on_hand - reserved DESC, warehouse_id LIMIT 1 FOR UPDATE;
    IF v_wh IS NULL THEN
      SET v_msg = CONCAT('Insufficient stock for SKU ', (SELECT sku_code FROM sku WHERE sku_id = v_nsku),
                         ' (needed ', v_qty, ')');
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_msg;
    END IF;
    UPDATE stock SET reserved = reserved + v_qty WHERE sku_id = v_nsku AND warehouse_id = v_wh;
    INSERT INTO stock_ledger(sku_id, warehouse_id, change_type, qty, ref_type, ref_id)
    VALUES (v_nsku, v_wh, 'RESERVE', v_qty, 'ORDER', p_order);
    UPDATE order_line SET warehouse_id = v_wh WHERE line_id = v_nline;
  END LOOP;
END$$

/* internal: give back every reserved-but-not-shipped unit exactly once */
CREATE PROCEDURE sp_release_order_stock(IN p_order INT)
BEGIN
  UPDATE stock s
    JOIN (SELECT sku_id, warehouse_id, SUM(qty - shipped_qty - cancelled_qty) AS q
            FROM order_line WHERE order_id = p_order AND warehouse_id IS NOT NULL
           GROUP BY sku_id, warehouse_id HAVING SUM(qty - shipped_qty - cancelled_qty) > 0) x
      ON x.sku_id = s.sku_id AND x.warehouse_id = s.warehouse_id
     SET s.reserved = s.reserved - x.q;
  INSERT INTO stock_ledger(sku_id, warehouse_id, change_type, qty, ref_type, ref_id)
  SELECT sku_id, warehouse_id, 'RELEASE', SUM(qty - shipped_qty - cancelled_qty), 'ORDER', p_order
    FROM order_line WHERE order_id = p_order AND warehouse_id IS NOT NULL
   GROUP BY sku_id, warehouse_id HAVING SUM(qty - shipped_qty - cancelled_qty) > 0;
  UPDATE order_line SET cancelled_qty = qty - shipped_qty
   WHERE order_id = p_order AND qty - shipped_qty > cancelled_qty;
END$$

/* internal: cancel an order that has not been paid yet */
CREATE PROCEDURE sp_cancel_order_core(IN p_order INT, IN p_reason VARCHAR(60))
BEGIN
  DECLARE v_old VARCHAR(20);
  SELECT status INTO v_old FROM order_hdr WHERE order_id = p_order;
  CALL sp_release_order_stock(p_order);
  UPDATE retry_queue SET status = 'DEAD', last_error = 'Order cancelled'
   WHERE job_type = 'PAYMENT' AND status = 'PENDING'
     AND ref_id IN (SELECT payment_id FROM payment WHERE order_id = p_order);
  UPDATE payment SET status = 'FAILED', last_error = 'Order cancelled'
   WHERE order_id = p_order AND status = 'PENDING';
  UPDATE order_hdr SET status = 'CANCELLED', cancel_reason = p_reason, reserve_expires_at = NULL
   WHERE order_id = p_order;
  CALL sp_log_history(p_order, 'CANCELLED', v_old, 'CANCELLED', p_reason);
END$$

CREATE PROCEDURE pkg_stock_reservation_reserve_order(IN p_order INT, IN p_debug_sleep INT, OUT p_status VARCHAR(300))
BEGIN
  DECLARE v_errno INT DEFAULT 0;
  DECLARE v_msg VARCHAR(500);
  DECLARE v_st VARCHAR(20) DEFAULT NULL;
  DECLARE v_text VARCHAR(120);
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_errno = MYSQL_ERRNO, v_msg = MESSAGE_TEXT;
    ROLLBACK;
    CALL sp_log_error('RESERVE_ORDER', p_order, v_errno, v_msg);
    COMMIT;
    SET p_status = CONCAT('FAILED: ', v_msg);
  END;
  START TRANSACTION;
  SELECT status INTO v_st FROM order_hdr WHERE order_id = p_order FOR UPDATE;
  IF v_st IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Order not found';
  END IF;
  IF v_st = 'RESERVED' THEN
    COMMIT;
    SET p_status = 'IDEMPOTENT: stock already reserved - nothing changed';
  ELSE
    IF v_st <> 'NEW' THEN
      SET v_text = CONCAT('Order cannot be reserved in status ', v_st);
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_text;
    END IF;
    CALL sp_reserve_order_core(p_order);
    IF p_debug_sleep > 0 THEN DO SLEEP(p_debug_sleep); END IF;     /* lets you race two sessions */
    UPDATE order_hdr SET status = 'RESERVED', reserve_expires_at = DATE_ADD(NOW(), INTERVAL 30 MINUTE)
     WHERE order_id = p_order;
    CALL sp_log_history(p_order, 'RESERVED', 'NEW', 'RESERVED', 'stock reserved');
    COMMIT;
    SET p_status = 'SUCCESS: stock reserved for 30 minutes';
  END IF;
END$$

/* batch reservation: associative-array stock map + window-function allocation, chunk by chunk.
   Conservative rule: an order is reserved only if EVERY line fits inside the stock that is
   still free after all earlier lines, so stock can never be oversold. */
CREATE PROCEDURE pkg_stock_reservation_reserve_batch(IN p_like VARCHAR(40), IN p_chunk INT,
    OUT p_reserved INT, OUT p_rejected INT, OUT p_status VARCHAR(300))
BEGIN
  DECLARE v_lo INT DEFAULT NULL;
  DECLARE v_hi INT DEFAULT NULL;
  DECLARE v_max INT DEFAULT NULL;
  DECLARE v_dummy INT DEFAULT 0;
  DECLARE v_errno INT DEFAULT 0;
  DECLARE v_msg VARCHAR(500);
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_errno = MYSQL_ERRNO, v_msg = MESSAGE_TEXT;
    ROLLBACK;
    CALL sp_log_error('RESERVE_BATCH', v_lo, v_errno, v_msg);
    COMMIT;
    SET p_status = CONCAT('FAILED: ', v_msg);
  END;
  SET p_reserved = 0; SET p_rejected = 0;
  SELECT MIN(order_id), MAX(order_id) INTO v_lo, v_max FROM order_hdr
   WHERE status = 'NEW' AND idempotency_key LIKE p_like;
  WHILE v_lo IS NOT NULL AND v_lo <= v_max DO
    SET v_hi = v_lo + p_chunk - 1;
    START TRANSACTION;
    SELECT COUNT(*) INTO v_dummy FROM stock FOR UPDATE;          /* lock stock for this chunk */

    DROP TEMPORARY TABLE IF EXISTS stock_map;                     /* the "associative array" */
    CREATE TEMPORARY TABLE stock_map (sku_id INT NOT NULL PRIMARY KEY, warehouse_id INT NOT NULL,
                                      avail INT NOT NULL) ENGINE=MEMORY;
    INSERT INTO stock_map(sku_id, warehouse_id, avail)
    SELECT t.sku_id, t.warehouse_id, t.avail
      FROM (SELECT sku_id, warehouse_id, on_hand - reserved AS avail,
                   ROW_NUMBER() OVER (PARTITION BY sku_id ORDER BY on_hand - reserved DESC, warehouse_id) AS rn
              FROM stock) t
     WHERE t.rn = 1;

    DROP TEMPORARY TABLE IF EXISTS tmp_chunk;
    CREATE TEMPORARY TABLE tmp_chunk (line_id BIGINT NOT NULL PRIMARY KEY, order_id INT NOT NULL,
                                      sku_id INT NOT NULL, qty INT NOT NULL, cum_qty BIGINT NOT NULL,
                                      KEY ix_tc (order_id));
    INSERT INTO tmp_chunk(line_id, order_id, sku_id, qty, cum_qty)
    SELECT l.line_id, l.order_id, l.sku_id, l.qty,
           SUM(l.qty) OVER (PARTITION BY l.sku_id ORDER BY l.order_id, l.line_id)
      FROM order_line l JOIN order_hdr h ON h.order_id = l.order_id
     WHERE l.order_id BETWEEN v_lo AND v_hi AND h.status = 'NEW' AND h.idempotency_key LIKE p_like;

    DROP TEMPORARY TABLE IF EXISTS tmp_bad;
    CREATE TEMPORARY TABLE tmp_bad (order_id INT NOT NULL PRIMARY KEY) ENGINE=MEMORY;
    INSERT INTO tmp_bad(order_id)
    SELECT DISTINCT c.order_id FROM tmp_chunk c
      LEFT JOIN stock_map m ON m.sku_id = c.sku_id
     WHERE c.cum_qty > COALESCE(m.avail, 0);

    UPDATE order_line l
      JOIN tmp_chunk c ON c.line_id = l.line_id
      JOIN stock_map m ON m.sku_id = c.sku_id
      LEFT JOIN tmp_bad b ON b.order_id = c.order_id
       SET l.warehouse_id = m.warehouse_id
     WHERE b.order_id IS NULL;

    UPDATE order_line l JOIN tmp_bad b ON b.order_id = l.order_id SET l.cancelled_qty = l.qty;

    INSERT INTO stock_ledger(sku_id, warehouse_id, change_type, qty, ref_type, ref_id)
    SELECT c.sku_id, m.warehouse_id, 'RESERVE', SUM(c.qty), 'BATCH', v_lo
      FROM tmp_chunk c JOIN stock_map m ON m.sku_id = c.sku_id
      LEFT JOIN tmp_bad b ON b.order_id = c.order_id
     WHERE b.order_id IS NULL GROUP BY c.sku_id, m.warehouse_id;

    UPDATE stock s
      JOIN (SELECT c.sku_id, m.warehouse_id, SUM(c.qty) AS q
              FROM tmp_chunk c JOIN stock_map m ON m.sku_id = c.sku_id
              LEFT JOIN tmp_bad b ON b.order_id = c.order_id
             WHERE b.order_id IS NULL GROUP BY c.sku_id, m.warehouse_id) x
        ON x.sku_id = s.sku_id AND x.warehouse_id = s.warehouse_id
       SET s.reserved = s.reserved + x.q;

    UPDATE order_hdr h
      JOIN (SELECT DISTINCT order_id FROM tmp_chunk) co ON co.order_id = h.order_id
      LEFT JOIN tmp_bad b ON b.order_id = h.order_id
       SET h.status = IF(b.order_id IS NULL, 'RESERVED', 'CANCELLED'),
           h.reserve_expires_at = IF(b.order_id IS NULL, DATE_ADD(NOW(), INTERVAL 30 MINUTE), NULL),
           h.cancel_reason = IF(b.order_id IS NULL, NULL, 'OUT_OF_STOCK')
     WHERE h.status = 'NEW';
    COMMIT;
    SET v_lo = v_hi + 1;
  END WHILE;
  SELECT COUNT(*) INTO p_reserved FROM order_hdr WHERE status = 'RESERVED' AND idempotency_key LIKE p_like;
  SELECT COUNT(*) INTO p_rejected FROM order_hdr WHERE status = 'CANCELLED' AND cancel_reason = 'OUT_OF_STOCK'
     AND idempotency_key LIKE p_like;
  DROP TEMPORARY TABLE IF EXISTS tmp_chunk;
  DROP TEMPORARY TABLE IF EXISTS tmp_bad;
  DROP TEMPORARY TABLE IF EXISTS stock_map;
  SET p_status = CONCAT('SUCCESS: ', p_reserved, ' orders reserved, ', p_rejected, ' rejected (out of stock)');
END$$

/* job: release stock of unpaid reservations whose 30 minutes ran out */
CREATE PROCEDURE pkg_stock_reservation_expire_unpaid(OUT p_expired INT)
BEGIN
  DECLARE v_id INT;
  DECLARE v_prev INT DEFAULT 0;
  DECLARE v_ok INT DEFAULT 0;
  DECLARE v_errno INT DEFAULT 0;
  DECLARE v_msg VARCHAR(500);
  SET p_expired = 0;
  exp_loop: LOOP
    SET v_id = NULL;
    SELECT MIN(order_id) INTO v_id FROM order_hdr
     WHERE status = 'RESERVED' AND reserve_expires_at < NOW() AND order_id > v_prev;
    IF v_id IS NULL THEN LEAVE exp_loop; END IF;
    SET v_prev = v_id;
    BEGIN
      DECLARE EXIT HANDLER FOR SQLEXCEPTION
      BEGIN
        GET DIAGNOSTICS CONDITION 1 v_errno = MYSQL_ERRNO, v_msg = MESSAGE_TEXT;
        ROLLBACK;
        CALL sp_log_error('EXPIRE_RESERVATION', v_id, v_errno, v_msg);
        COMMIT;
      END;
      START TRANSACTION;
      SELECT COUNT(*) INTO v_ok FROM order_hdr
       WHERE order_id = v_id AND status = 'RESERVED' AND reserve_expires_at < NOW() FOR UPDATE;
      IF v_ok = 1 THEN
        CALL sp_cancel_order_core(v_id, 'RESERVATION_EXPIRED');
        SET p_expired = p_expired + 1;
      END IF;
      COMMIT;
    END;
  END LOOP;
END$$

CREATE PROCEDURE pkg_order_engine_cancel_order(IN p_order INT, OUT p_status VARCHAR(300))
BEGIN
  DECLARE v_errno INT DEFAULT 0;
  DECLARE v_msg VARCHAR(500);
  DECLARE v_st VARCHAR(20) DEFAULT NULL;
  DECLARE v_text VARCHAR(120);
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_errno = MYSQL_ERRNO, v_msg = MESSAGE_TEXT;
    ROLLBACK;
    CALL sp_log_error('CANCEL_ORDER', p_order, v_errno, v_msg);
    COMMIT;
    SET p_status = CONCAT('FAILED: ', v_msg);
  END;
  START TRANSACTION;
  SELECT status INTO v_st FROM order_hdr WHERE order_id = p_order FOR UPDATE;
  IF v_st IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Order not found';
  END IF;
  IF v_st = 'CANCELLED' THEN
    COMMIT;
    SET p_status = 'IDEMPOTENT: order already cancelled - stock not released again';
  ELSE
    IF v_st NOT IN ('NEW','RESERVED') THEN
      SET v_text = CONCAT('Order cannot be cancelled in status ', v_st, ' (use refund)');
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_text;
    END IF;
    CALL sp_cancel_order_core(p_order, 'CUSTOMER');
    COMMIT;
    SET p_status = 'SUCCESS: order cancelled and stock released';
  END IF;
END$$

/* -------------------------- PKG_PAYMENT_ORCH ---------------------- */
CREATE PROCEDURE sp_apply_capture(IN p_order INT, IN p_payment INT)
BEGIN
  UPDATE payment SET status = 'CAPTURED', last_error = NULL WHERE payment_id = p_payment;
  UPDATE order_hdr SET status = 'PAID', reserve_expires_at = NULL WHERE order_id = p_order;
  CALL sp_log_history(p_order, 'PAID', 'RESERVED', 'PAID', CONCAT('payment ', p_payment, ' captured'));
END$$

/* capture AFTER stock is reserved. The idempotency key makes client retries harmless. */
CREATE PROCEDURE pkg_payment_orch_capture(IN p_order INT, IN p_idem VARCHAR(40),
    IN p_amount DECIMAL(14,2), OUT p_status VARCHAR(300))
BEGIN
  DECLARE v_errno INT DEFAULT 0;
  DECLARE v_msg VARCHAR(500);
  DECLARE v_pay INT DEFAULT NULL;
  DECLARE v_pst VARCHAR(12) DEFAULT NULL;
  DECLARE v_ost VARCHAR(20) DEFAULT NULL;
  DECLARE v_total DECIMAL(14,2);
  DECLARE v_gw VARCHAR(10) DEFAULT 'OK';
  DECLARE v_text VARCHAR(120);
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_errno = MYSQL_ERRNO, v_msg = MESSAGE_TEXT;
    ROLLBACK;
    CALL sp_log_error('CAPTURE_PAYMENT', p_order, v_errno, v_msg);
    COMMIT;
    SET p_status = CONCAT('FAILED: ', v_msg);
  END;
  START TRANSACTION;
  SELECT payment_id, status INTO v_pay, v_pst FROM payment WHERE idem_key = p_idem FOR UPDATE;
  IF v_pay IS NOT NULL THEN
    COMMIT;
    SET p_status = CONCAT('IDEMPOTENT: payment with this key is already ', v_pst, ' - nothing changed');
  ELSE
    SELECT status, total INTO v_ost, v_total FROM order_hdr WHERE order_id = p_order FOR UPDATE;
    IF v_ost IS NULL THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Order not found';
    END IF;
    IF v_ost <> 'RESERVED' THEN
      SET v_text = CONCAT('Stock is not reserved (order status ', v_ost, ') - reserve inventory before payment');
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_text;
    END IF;
    IF p_amount <> v_total THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Amount does not match the order total';
    END IF;
    SELECT gw_mode INTO v_gw FROM gateway_sim WHERE id = 1;
    INSERT INTO payment(order_id, idem_key, amount, status, attempts)
    VALUES (p_order, p_idem, p_amount, 'PENDING', 1);
    SET v_pay = LAST_INSERT_ID();
    IF v_gw = 'OK' THEN
      CALL sp_apply_capture(p_order, v_pay);
      COMMIT;
      SET p_status = 'SUCCESS: payment captured, order is PAID';
    ELSEIF v_gw = 'TIMEOUT' THEN
      UPDATE payment SET last_error = 'Gateway timeout' WHERE payment_id = v_pay;
      INSERT INTO retry_queue(job_type, ref_id, attempts, next_attempt_at, last_error)
      VALUES ('PAYMENT', v_pay, 1, DATE_ADD(NOW(), INTERVAL 1 MINUTE), 'Gateway timeout');
      COMMIT;
      SET p_status = 'PENDING: gateway timeout - retry queued (safe: same idempotency key)';
    ELSE
      UPDATE payment SET status = 'FAILED', last_error = 'Card declined' WHERE payment_id = v_pay;
      COMMIT;
      SET p_status = 'DECLINED: payment failed, order stays reserved until it expires';
    END IF;
  END IF;
END$$

/* retry worker: claims due jobs with SKIP LOCKED; every outcome is idempotent */
CREATE PROCEDURE pkg_payment_orch_retry_worker(IN p_batch INT, OUT p_done INT, OUT p_retried INT, OUT p_dead INT)
BEGIN
  DECLARE v_n INT DEFAULT 0;
  DECLARE v_job BIGINT DEFAULT NULL;
  DECLARE v_pay INT; DECLARE v_att INT DEFAULT 0; DECLARE v_order INT;
  DECLARE v_pst VARCHAR(12); DECLARE v_ost VARCHAR(20); DECLARE v_gw VARCHAR(10);
  DECLARE v_errno INT DEFAULT 0; DECLARE v_msg VARCHAR(500);
  SET p_done = 0; SET p_retried = 0; SET p_dead = 0;
  WHILE v_n < p_batch DO
    SET v_n = v_n + 1;
    BEGIN
      DECLARE EXIT HANDLER FOR SQLEXCEPTION
      BEGIN
        GET DIAGNOSTICS CONDITION 1 v_errno = MYSQL_ERRNO, v_msg = MESSAGE_TEXT;
        ROLLBACK;
        CALL sp_log_error('PAYMENT_RETRY', v_job, v_errno, v_msg);
        COMMIT;
      END;
      SET v_job = NULL;
      START TRANSACTION;
      SELECT job_id, ref_id, attempts INTO v_job, v_pay, v_att FROM retry_queue
       WHERE job_type = 'PAYMENT' AND status = 'PENDING' AND next_attempt_at <= NOW()
       ORDER BY job_id LIMIT 1 FOR UPDATE SKIP LOCKED;
      IF v_job IS NULL THEN
        COMMIT;
        SET v_n = p_batch;
      ELSE
        SELECT order_id, status INTO v_order, v_pst FROM payment WHERE payment_id = v_pay FOR UPDATE;
        SELECT status INTO v_ost FROM order_hdr WHERE order_id = v_order FOR UPDATE;
        SELECT gw_mode INTO v_gw FROM gateway_sim WHERE id = 1;
        IF v_pst = 'CAPTURED' THEN
          UPDATE retry_queue SET status = 'DONE', last_error = 'Already captured - nothing to do' WHERE job_id = v_job;
          SET p_done = p_done + 1;
        ELSEIF v_ost <> 'RESERVED' THEN
          UPDATE payment SET status = 'FAILED', last_error = 'Order no longer payable' WHERE payment_id = v_pay;
          UPDATE retry_queue SET status = 'DEAD', last_error = 'Order no longer payable' WHERE job_id = v_job;
          SET p_dead = p_dead + 1;
        ELSEIF v_gw = 'OK' THEN
          CALL sp_apply_capture(v_order, v_pay);
          UPDATE payment SET attempts = attempts + 1 WHERE payment_id = v_pay;
          UPDATE retry_queue SET status = 'DONE', attempts = attempts + 1, last_error = NULL WHERE job_id = v_job;
          SET p_done = p_done + 1;
        ELSEIF v_gw = 'DECLINE' THEN
          UPDATE payment SET status = 'FAILED', last_error = 'Card declined on retry' WHERE payment_id = v_pay;
          UPDATE retry_queue SET status = 'DEAD', attempts = attempts + 1, last_error = 'Card declined' WHERE job_id = v_job;
          SET p_dead = p_dead + 1;
        ELSEIF v_att + 1 >= 3 THEN
          UPDATE payment SET status = 'FAILED', attempts = attempts + 1, last_error = 'Timeout - retries exhausted'
           WHERE payment_id = v_pay;
          UPDATE retry_queue SET status = 'DEAD', attempts = attempts + 1, last_error = 'Timeout - retries exhausted'
           WHERE job_id = v_job;
          CALL sp_cancel_order_core(v_order, 'PAYMENT_TIMEOUT');
          SET p_dead = p_dead + 1;
        ELSE
          UPDATE payment SET attempts = attempts + 1, last_error = 'Gateway timeout' WHERE payment_id = v_pay;
          UPDATE retry_queue SET attempts = attempts + 1, last_error = 'Gateway timeout - will retry',
                 next_attempt_at = DATE_ADD(NOW(), INTERVAL (v_att + 1) MINUTE) WHERE job_id = v_job;
          SET p_retried = p_retried + 1;
        END IF;
        COMMIT;
      END IF;
    END;
  END WHILE;
END$$

/* --------------------------- PKG_ORDER_ENGINE : ship ------------------ */
/* split shipments: one shipment per seller per call */
CREATE PROCEDURE pkg_order_engine_ship_seller(IN p_order INT, IN p_seller INT, OUT p_status VARCHAR(300))
BEGIN
  DECLARE v_errno INT DEFAULT 0;
  DECLARE v_msg VARCHAR(500);
  DECLARE v_st VARCHAR(20) DEFAULT NULL;
  DECLARE v_ship INT;
  DECLARE v_cnt INT DEFAULT 0;
  DECLARE v_left INT DEFAULT 0;
  DECLARE v_new VARCHAR(20);
  DECLARE v_text VARCHAR(120);
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_errno = MYSQL_ERRNO, v_msg = MESSAGE_TEXT;
    ROLLBACK;
    CALL sp_log_error('SHIP_SELLER', p_order, v_errno, v_msg);
    COMMIT;
    SET p_status = CONCAT('FAILED: ', v_msg);
  END;
  START TRANSACTION;
  SELECT status INTO v_st FROM order_hdr WHERE order_id = p_order FOR UPDATE;
  IF v_st IS NULL THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Order not found';
  END IF;
  IF v_st NOT IN ('PAID','PARTIALLY_SHIPPED') THEN
    SET v_text = CONCAT('Order is not ready to ship (status ', v_st, ')');
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_text;
  END IF;
  SELECT COUNT(*) INTO v_cnt FROM order_line
   WHERE order_id = p_order AND seller_id = p_seller AND qty - shipped_qty - cancelled_qty > 0 FOR UPDATE;
  IF v_cnt = 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Nothing left to ship for this seller';
  END IF;
  INSERT INTO shipment(order_id, seller_id) VALUES (p_order, p_seller);
  SET v_ship = LAST_INSERT_ID();
  INSERT INTO shipment_line(shipment_id, line_id, qty)
  SELECT v_ship, line_id, qty - shipped_qty - cancelled_qty FROM order_line
   WHERE order_id = p_order AND seller_id = p_seller AND qty - shipped_qty - cancelled_qty > 0;
  UPDATE stock s
    JOIN (SELECT l.sku_id, l.warehouse_id, SUM(sl.qty) AS q
            FROM shipment_line sl JOIN order_line l ON l.line_id = sl.line_id
           WHERE sl.shipment_id = v_ship GROUP BY l.sku_id, l.warehouse_id) x
      ON x.sku_id = s.sku_id AND x.warehouse_id = s.warehouse_id
     SET s.on_hand = s.on_hand - x.q, s.reserved = s.reserved - x.q;
  INSERT INTO stock_ledger(sku_id, warehouse_id, change_type, qty, ref_type, ref_id)
  SELECT l.sku_id, l.warehouse_id, 'SHIP', SUM(sl.qty), 'SHIPMENT', v_ship
    FROM shipment_line sl JOIN order_line l ON l.line_id = sl.line_id
   WHERE sl.shipment_id = v_ship GROUP BY l.sku_id, l.warehouse_id;
  UPDATE order_line l JOIN shipment_line sl ON sl.line_id = l.line_id
     SET l.shipped_qty = l.shipped_qty + sl.qty
   WHERE sl.shipment_id = v_ship;
  SELECT COUNT(*) INTO v_left FROM order_line WHERE order_id = p_order AND qty - shipped_qty - cancelled_qty > 0;
  SET v_new = IF(v_left = 0, 'SHIPPED', 'PARTIALLY_SHIPPED');
  UPDATE order_hdr SET status = v_new WHERE order_id = p_order;
  CALL sp_log_history(p_order, 'SHIPMENT', v_st, v_new, CONCAT('seller ', p_seller, ' shipment ', v_ship));
  COMMIT;
  SET p_status = CONCAT('SUCCESS: shipment ', v_ship, ' created, order is ', v_new);
END$$

/* --------------------------- PKG_RETURN_FLOW ---------------------- */
CREATE PROCEDURE pkg_return_flow_refund_line(IN p_order INT, IN p_line BIGINT, IN p_qty INT,
    IN p_idem VARCHAR(40), OUT p_status VARCHAR(300))
BEGIN
  DECLARE v_errno INT DEFAULT 0;
  DECLARE v_msg VARCHAR(500);
  DECLARE v_prev INT DEFAULT NULL;
  DECLARE v_ost VARCHAR(20) DEFAULT NULL;
  DECLARE v_lqty INT DEFAULT NULL;
  DECLARE v_shipped INT DEFAULT 0;
  DECLARE v_ret INT DEFAULT 0;
  DECLARE v_net DECIMAL(14,2) DEFAULT 0;
  DECLARE v_sku INT; DECLARE v_wh INT;
  DECLARE v_amt DECIMAL(14,2) DEFAULT 0;
  DECLARE v_text VARCHAR(120);
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_errno = MYSQL_ERRNO, v_msg = MESSAGE_TEXT;
    ROLLBACK;
    CALL sp_log_error('REFUND_LINE', p_order, v_errno, v_msg);
    COMMIT;
    SET p_status = CONCAT('FAILED: ', v_msg);
  END;
  START TRANSACTION;
  SELECT return_id INTO v_prev FROM return_hdr WHERE idem_key = p_idem;
  IF v_prev IS NOT NULL THEN
    COMMIT;
    SET p_status = 'IDEMPOTENT: this return was already processed - nothing changed';
  ELSE
    SELECT status INTO v_ost FROM order_hdr WHERE order_id = p_order FOR UPDATE;
    IF v_ost IS NULL THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Order not found';
    END IF;
    IF v_ost NOT IN ('PARTIALLY_SHIPPED','SHIPPED') THEN
      SET v_text = CONCAT('Only shipped goods can be returned (order status ', v_ost, ')');
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_text;
    END IF;
    SELECT qty, shipped_qty, returned_qty, line_net, sku_id, warehouse_id
      INTO v_lqty, v_shipped, v_ret, v_net, v_sku, v_wh
      FROM order_line WHERE line_id = p_line AND order_id = p_order FOR UPDATE;
    IF v_lqty IS NULL THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Line not found on this order';
    END IF;
    IF p_qty IS NULL OR p_qty <= 0 OR p_qty > v_shipped - v_ret THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Return quantity exceeds shipped, not-yet-returned quantity';
    END IF;
    SET v_amt = ROUND(v_net * (v_ret + p_qty) / v_lqty, 2) - ROUND(v_net * v_ret / v_lqty, 2);
    UPDATE order_line SET returned_qty = returned_qty + p_qty WHERE line_id = p_line;
    UPDATE stock SET on_hand = on_hand + p_qty WHERE sku_id = v_sku AND warehouse_id = v_wh;
    INSERT INTO stock_ledger(sku_id, warehouse_id, change_type, qty, ref_type, ref_id)
    VALUES (v_sku, v_wh, 'RETURN', p_qty, 'ORDER', p_order);
    UPDATE order_hdr SET refunded_amount = refunded_amount + v_amt WHERE order_id = p_order;
    INSERT INTO return_hdr(order_id, line_id, qty, refund_amount, kind, idem_key)
    VALUES (p_order, p_line, p_qty, v_amt, 'PARTIAL', p_idem);
    CALL sp_log_history(p_order, 'RETURN', v_ost, v_ost, CONCAT('line ', p_line, ' qty ', p_qty, ' refund ', v_amt));
    COMMIT;
    SET p_status = CONCAT('SUCCESS: partial refund ', v_amt, ' issued, stock returned');
  END IF;
END$$

CREATE PROCEDURE pkg_return_flow_refund_order(IN p_order INT, IN p_idem VARCHAR(40), OUT p_status VARCHAR(300))
BEGIN
  DECLARE v_errno INT DEFAULT 0;
  DECLARE v_msg VARCHAR(500);
  DECLARE v_prev INT DEFAULT NULL;
  DECLARE v_ost VARCHAR(20) DEFAULT NULL;
  DECLARE v_total DECIMAL(14,2) DEFAULT 0;
  DECLARE v_ref DECIMAL(14,2) DEFAULT 0;
  DECLARE v_amt DECIMAL(14,2) DEFAULT 0;
  DECLARE v_text VARCHAR(120);
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_errno = MYSQL_ERRNO, v_msg = MESSAGE_TEXT;
    ROLLBACK;
    CALL sp_log_error('REFUND_ORDER', p_order, v_errno, v_msg);
    COMMIT;
    SET p_status = CONCAT('FAILED: ', v_msg);
  END;
  START TRANSACTION;
  SELECT return_id INTO v_prev FROM return_hdr WHERE idem_key = p_idem;
  IF v_prev IS NOT NULL THEN
    COMMIT;
    SET p_status = 'IDEMPOTENT: this refund was already processed - nothing changed';
  ELSE
    SELECT status, total, refunded_amount INTO v_ost, v_total, v_ref
      FROM order_hdr WHERE order_id = p_order FOR UPDATE;
    IF v_ost IS NULL THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Order not found';
    END IF;
    IF v_ost = 'REFUNDED' THEN
      COMMIT;
      SET p_status = 'IDEMPOTENT: order already fully refunded - nothing changed';
    ELSE
      IF v_ost NOT IN ('PAID','PARTIALLY_SHIPPED','SHIPPED') THEN
        SET v_text = CONCAT('Order cannot be refunded in status ', v_ost);
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_text;
      END IF;
      CALL sp_release_order_stock(p_order);                  /* not shipped yet: free the reservation */
      UPDATE stock s                                         /* shipped, not returned: back to shelf */
        JOIN (SELECT sku_id, warehouse_id, SUM(shipped_qty - returned_qty) AS q
                FROM order_line WHERE order_id = p_order AND warehouse_id IS NOT NULL
               GROUP BY sku_id, warehouse_id HAVING SUM(shipped_qty - returned_qty) > 0) x
          ON x.sku_id = s.sku_id AND x.warehouse_id = s.warehouse_id
         SET s.on_hand = s.on_hand + x.q;
      INSERT INTO stock_ledger(sku_id, warehouse_id, change_type, qty, ref_type, ref_id)
      SELECT sku_id, warehouse_id, 'RETURN', SUM(shipped_qty - returned_qty), 'ORDER', p_order
        FROM order_line WHERE order_id = p_order AND warehouse_id IS NOT NULL
       GROUP BY sku_id, warehouse_id HAVING SUM(shipped_qty - returned_qty) > 0;
      UPDATE order_line SET returned_qty = shipped_qty WHERE order_id = p_order AND returned_qty < shipped_qty;
      SET v_amt = v_total - v_ref;
      UPDATE order_hdr SET status = 'REFUNDED', refunded_amount = total WHERE order_id = p_order;
      UPDATE payment SET status = 'REFUNDED' WHERE order_id = p_order AND status = 'CAPTURED';
      INSERT INTO return_hdr(order_id, line_id, qty, refund_amount, kind, idem_key)
      VALUES (p_order, NULL, NULL, v_amt, 'FULL', p_idem);
      CALL sp_log_history(p_order, 'REFUNDED', v_ost, 'REFUNDED', CONCAT('full refund ', v_amt));
      COMMIT;
      SET p_status = CONCAT('SUCCESS: full refund ', v_amt, ' issued, stock restored');
    END IF;
  END IF;
END$$

/* ------------------------ PKG_SELLER_SETTLEMENT ------------------- */
/* Incremental and idempotent: each run settles only what changed since the last run
   (new shipped units, new returned units).  Refunded / cancelled value is never paid out. */
CREATE PROCEDURE pkg_seller_settlement_run(OUT p_run INT, OUT p_sellers INT, OUT p_status VARCHAR(300))
BEGIN
  DECLARE v_errno INT DEFAULT 0;
  DECLARE v_msg VARCHAR(500);
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_errno = MYSQL_ERRNO, v_msg = MESSAGE_TEXT;
    ROLLBACK;
    CALL sp_log_error('SETTLEMENT_RUN', 0, v_errno, v_msg);
    COMMIT;
    SET p_run = NULL; SET p_sellers = 0; SET p_status = CONCAT('FAILED: ', v_msg);
  END;
  SET p_run = NULL; SET p_sellers = 0;
  START TRANSACTION;
  INSERT INTO settlement_run() VALUES ();
  SET p_run = LAST_INSERT_ID();
  INSERT INTO settlement(run_id, seller_id, gross, refunds, net_sales, commission, payout)
  SELECT p_run, d.seller_id, d.gross, d.refunds, d.gross - d.refunds,
         ROUND((d.gross - d.refunds) * sl.commission_pct / 100, 2),
         (d.gross - d.refunds) - ROUND((d.gross - d.refunds) * sl.commission_pct / 100, 2)
    FROM (SELECT seller_id,
                 SUM(ROUND(line_net * shipped_qty / qty, 2) - ROUND(line_net * settled_shipped_qty / qty, 2))   AS gross,
                 SUM(ROUND(line_net * returned_qty / qty, 2) - ROUND(line_net * settled_returned_qty / qty, 2)) AS refunds
            FROM order_line
           WHERE shipped_qty <> settled_shipped_qty OR returned_qty <> settled_returned_qty
           GROUP BY seller_id) d
    JOIN seller sl ON sl.seller_id = d.seller_id;
  SET p_sellers = ROW_COUNT();
  UPDATE order_line SET settled_shipped_qty = shipped_qty, settled_returned_qty = returned_qty
   WHERE shipped_qty <> settled_shipped_qty OR returned_qty <> settled_returned_qty;
  IF p_sellers = 0 THEN
    DELETE FROM settlement_run WHERE run_id = p_run;
    SET p_run = NULL;
    COMMIT;
    SET p_status = 'IDEMPOTENT: nothing new to settle';
  ELSE
    UPDATE settlement_run SET sellers = p_sellers WHERE run_id = p_run;
    COMMIT;
    SET p_status = CONCAT('SUCCESS: run ', p_run, ' settled ', p_sellers, ' seller(s)');
  END IF;
END$$

/* report procedure (pipelined-function equivalent): returns rows with a running total */
CREATE PROCEDURE pkg_seller_settlement_report(IN p_run INT)
BEGIN
  SELECT st.run_id, sl.name AS seller, st.gross, st.refunds, st.net_sales, st.commission, st.payout,
         SUM(st.payout) OVER (PARTITION BY st.run_id ORDER BY st.seller_id) AS running_payout
    FROM settlement st JOIN seller sl ON sl.seller_id = st.seller_id
   WHERE p_run IS NULL OR st.run_id = p_run
   ORDER BY st.run_id, st.seller_id;
END$$

/* ----------------------- PKG_ORDER_ENGINE : 100K batch ------------- */
CREATE PROCEDURE pkg_order_engine_load_batch(IN p_batch INT, IN p_chunk INT,
    OUT p_orders INT, OUT p_lines INT, OUT p_errors INT, OUT p_status VARCHAR(300))
BEGIN
  DECLARE v_lo BIGINT DEFAULT NULL;
  DECLARE v_hi BIGINT DEFAULT NULL;
  DECLARE v_max BIGINT DEFAULT NULL;
  DECLARE v_errno INT DEFAULT 0;
  DECLARE v_msg VARCHAR(500);
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    GET DIAGNOSTICS CONDITION 1 v_errno = MYSQL_ERRNO, v_msg = MESSAGE_TEXT;
    ROLLBACK;
    SET @bulk_load = 0;
    CALL sp_log_error('LOAD_BATCH', p_batch, v_errno, v_msg);
    COMMIT;
    SET p_status = CONCAT('FAILED: ', v_msg);
  END;
  SET p_orders = 0; SET p_lines = 0; SET p_errors = 0;
  SET @bulk_load = 1;

  /* 1. validate every staged row at once (FORALL SAVE EXCEPTIONS): bad rows are logged,
        good rows still load */
  START TRANSACTION;
  UPDATE stg_order_line
     SET status = 'ERROR',
         err = CASE WHEN customer_id IS NULL THEN 'Missing customer'
                    WHEN qty < 1 OR qty > 99 THEN 'Invalid quantity'
                    ELSE 'Unknown SKU' END
   WHERE batch_id = p_batch AND status = 'NEW'
     AND (customer_id IS NULL OR qty < 1 OR qty > 99 OR sku_id NOT IN (SELECT sku_id FROM sku));
  INSERT INTO exception_log(source_name, ref_id, error_no, error_msg)
  SELECT 'BULK_LOAD', stg_id, 0, err FROM stg_order_line
   WHERE batch_id = p_batch AND status = 'ERROR' AND logged = 0;
  UPDATE stg_order_line SET logged = 1 WHERE batch_id = p_batch AND status = 'ERROR' AND logged = 0;
  COMMIT;

  /* 2. one order header per external reference; the unique idempotency key makes re-runs safe */
  START TRANSACTION;
  INSERT INTO order_hdr(customer_id, status, idempotency_key)
  SELECT MIN(customer_id), 'NEW', ext_order_ref FROM stg_order_line
   WHERE batch_id = p_batch AND status = 'NEW' GROUP BY ext_order_ref
  ON DUPLICATE KEY UPDATE order_id = order_id;
  COMMIT;

  /* 3. load the lines chunk by chunk (BULK COLLECT ... LIMIT) */
  SELECT MIN(stg_id), MAX(stg_id) INTO v_lo, v_max FROM stg_order_line WHERE batch_id = p_batch AND status = 'NEW';
  WHILE v_lo IS NOT NULL AND v_lo <= v_max DO
    SET v_hi = v_lo + p_chunk - 1;
    START TRANSACTION;
    INSERT INTO order_line(order_id, sku_id, seller_id, qty, unit_price, line_net)
    SELECT h.order_id, g.sku_id, p.seller_id, g.qty, s.price, ROUND(g.qty * s.price, 2)
      FROM stg_order_line g
      JOIN order_hdr h ON h.idempotency_key = g.ext_order_ref
      JOIN sku s ON s.sku_id = g.sku_id
      JOIN product p ON p.product_id = s.product_id
     WHERE g.batch_id = p_batch AND g.status = 'NEW' AND g.stg_id BETWEEN v_lo AND v_hi;
    SET p_lines = p_lines + ROW_COUNT();
    UPDATE stg_order_line SET status = 'LOADED'
     WHERE batch_id = p_batch AND status = 'NEW' AND stg_id BETWEEN v_lo AND v_hi;
    COMMIT;
    SET v_lo = v_hi + 1;
  END WHILE;

  /* 4. aggregate step (compound trigger AFTER STATEMENT): totals for all new orders */
  START TRANSACTION;
  UPDATE order_hdr h
    JOIN (SELECT order_id, SUM(line_net) AS amt FROM order_line GROUP BY order_id) x ON x.order_id = h.order_id
     SET h.subtotal = x.amt, h.total = x.amt
   WHERE h.status = 'NEW' AND h.subtotal = 0 AND h.idempotency_key LIKE CONCAT('B', p_batch, '-%');
  COMMIT;
  SET @bulk_load = 0;

  SELECT COUNT(*) INTO p_orders FROM order_hdr WHERE idempotency_key LIKE CONCAT('B', p_batch, '-%');
  SELECT COUNT(*) INTO p_errors FROM stg_order_line WHERE batch_id = p_batch AND status = 'ERROR';
  SET p_status = CONCAT('SUCCESS: ', p_lines, ' lines loaded this run, ', p_errors, ' bad rows logged');
END$$

DELIMITER ;

/* ===================== 5. SCHEDULER (retry + settlement jobs) ======= */
/* To switch the scheduler on (admin right needed): SET GLOBAL event_scheduler = ON; */
CREATE EVENT ev_payment_retry ON SCHEDULE EVERY 1 MINUTE
  DO CALL pkg_payment_orch_retry_worker(50, @job_done, @job_retry, @job_dead);
CREATE EVENT ev_expire_reservations ON SCHEDULE EVERY 1 MINUTE
  DO CALL pkg_stock_reservation_expire_unpaid(@job_expired);
CREATE EVENT ev_seller_settlement ON SCHEDULE EVERY 1 DAY
  DO CALL pkg_seller_settlement_run(@job_run, @job_sellers, @job_status);

/* ===================== 6. VIEWS ===================================== */
CREATE OR REPLACE VIEW v_seller_recon AS
SELECT sl.seller_id, sl.name AS seller,
       COALESCE(x.net_from_orders, 0) AS net_from_orders,
       COALESCE(st.net_settled, 0)    AS net_settled,
       COALESCE(x.net_from_orders, 0) - COALESCE(st.net_settled, 0) AS difference,
       COALESCE(st.commission, 0) AS commission, COALESCE(st.payout, 0) AS payout,
       CASE WHEN COALESCE(x.net_from_orders, 0) = COALESCE(st.net_settled, 0)
             AND COALESCE(st.net_settled, 0) = COALESCE(st.commission, 0) + COALESCE(st.payout, 0)
            THEN 'RECONCILED' ELSE 'MISMATCH' END AS result
  FROM seller sl
  LEFT JOIN (SELECT seller_id,
                    SUM(ROUND(line_net * shipped_qty / qty, 2) - ROUND(line_net * returned_qty / qty, 2)) AS net_from_orders
               FROM order_line GROUP BY seller_id) x ON x.seller_id = sl.seller_id
  LEFT JOIN (SELECT seller_id, SUM(net_sales) AS net_settled, SUM(commission) AS commission, SUM(payout) AS payout
               FROM settlement GROUP BY seller_id) st ON st.seller_id = sl.seller_id;

CREATE OR REPLACE VIEW v_stock_integrity AS
SELECT s.sku_id, s.warehouse_id, s.on_hand, s.reserved,
       COALESCE(l.receipts, 0) + COALESCE(l.returns, 0) - COALESCE(l.ships, 0) AS on_hand_from_ledger,
       COALESCE(l.reserves, 0) - COALESCE(l.releases, 0) - COALESCE(l.ships, 0) AS reserved_from_ledger
  FROM stock s
  LEFT JOIN (SELECT sku_id, warehouse_id,
                    SUM(CASE WHEN change_type = 'RECEIPT' THEN qty ELSE 0 END) AS receipts,
                    SUM(CASE WHEN change_type = 'RETURN'  THEN qty ELSE 0 END) AS returns,
                    SUM(CASE WHEN change_type = 'SHIP'    THEN qty ELSE 0 END) AS ships,
                    SUM(CASE WHEN change_type = 'RESERVE' THEN qty ELSE 0 END) AS reserves,
                    SUM(CASE WHEN change_type = 'RELEASE' THEN qty ELSE 0 END) AS releases
               FROM stock_ledger GROUP BY sku_id, warehouse_id) l
    ON l.sku_id = s.sku_id AND l.warehouse_id = s.warehouse_id;

/* ===================== 7. VERIFICATION SCENARIOS ==================== */
INSERT INTO cart(customer_id) VALUES (1),(2),(2),(3),(4),(3),(5),(5),(6),(6),(5),(1),(4),(5),(6);
INSERT INTO cart_item(cart_id, sku_id, qty) VALUES
 (1,1,1),(1,3,2),(1,6,1),(1,4,1),
 (2,6,1),
 (3,2,1),(3,5,1),
 (4,7,1),
 (5,8,1),
 (6,7,1),
 (7,1,1),(7,9,6),
 (8,9,3),(9,9,3),(10,9,2),(11,9,1),
 (12,8,1),
 (13,7,2),(13,5,1),
 (14,10,1),(15,10,1);

/* ---- A. secure search + result cache (opens result tabs) ---- */
CALL pkg_catalog_cache_refresh();
CALL pkg_product_search_search('phone', NULL, NULL, 'price', 'ASC');
CALL pkg_product_search_search(NULL, NULL, NULL, 'price; DROP TABLE sku', 'ASC');      /* injection attempt */
UPDATE sku SET price = 520.00 WHERE sku_id = 1;
UPDATE sku SET price = 500.00 WHERE sku_id = 1;
INSERT INTO test_result(scenario, outcome) VALUES ('A1 Price change marks catalog cache stale (expect 1)',
  (SELECT stale FROM cache_state WHERE id = 1));
CALL sp_cache_ensure();
INSERT INTO test_result(scenario, outcome) VALUES ('A2 Cache refreshed on next search (expect 0)',
  (SELECT stale FROM cache_state WHERE id = 1));

/* ---- B. checkout, promotions, idempotency ---- */
CALL pkg_order_engine_checkout(1,1,'SAVE10','CHK-1',@o1,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('B1 Checkout 4 lines / 3 sellers with SAVE10', @s);
CALL pkg_order_engine_checkout(1,1,'SAVE10','CHK-1',@o1x,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('B2 Same idempotency key again', CONCAT(@s, ' | same order id: ', IF(@o1x = @o1, 'yes', 'NO')));
CALL pkg_order_engine_checkout(2,2,'SAVE10','CHK-2',@ox,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('B3 Promotion minimum not reached', @s);
CALL pkg_order_engine_checkout(2,2,'OLD5','CHK-2B',@ox,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('B4 Expired promotion code', @s);
CALL pkg_order_engine_checkout(2,3,'FIRST20','CHK-3',@o2,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('B5 FIRST20 (single-use) first order', @s);
CALL pkg_order_engine_checkout(3,6,'FIRST20','CHK-6',@ox,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('B6 FIRST20 second use blocked', @s);
CALL pkg_order_engine_checkout(3,4,NULL,'CHK-4',@o3,@s);
CALL pkg_order_engine_checkout(4,5,NULL,'CHK-5',@o4,@s);
CALL pkg_order_engine_checkout(4,13,NULL,'CHK-13',@o5,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('B7 Three plain orders created', CONCAT('orders ', @o3, ', ', @o4, ', ', @o5));

/* ---- C. reserve inventory BEFORE payment, never oversell ---- */
CALL pkg_payment_orch_capture(@o1,'PAY-O1',(SELECT total FROM order_hdr WHERE order_id=@o1),@s);
INSERT INTO test_result(scenario, outcome) VALUES ('C1 Pay before reserving stock', @s);
CALL pkg_stock_reservation_reserve_order(@o1,0,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('C2 Reserve order 1', @s);
CALL pkg_stock_reservation_reserve_order(@o1,0,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('C3 Reserve order 1 again', @s);
CALL pkg_stock_reservation_reserve_order(@o2,0,@s);
CALL pkg_stock_reservation_reserve_order(@o3,0,@s);
CALL pkg_stock_reservation_reserve_order(@o4,0,@s);
CALL pkg_stock_reservation_reserve_order(@o5,0,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('C4 Orders 2-5 reserved', (SELECT GROUP_CONCAT(CONCAT('#',order_id,'=',status) ORDER BY order_id SEPARATOR ', ') FROM order_hdr WHERE order_id IN (@o2,@o3,@o4,@o5)));

CALL pkg_order_engine_checkout(5,7,NULL,'CHK-7',@o6,@s);
CALL pkg_stock_reservation_reserve_order(@o6,0,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('C5 Oversell: 1 phone + 6 RARE (only 5 exist)', @s);
INSERT INTO test_result(scenario, outcome) VALUES ('C6 All-or-nothing: PHN-128 reserved is still 1 (expect 1)',
  (SELECT SUM(reserved) FROM stock WHERE sku_id = 1));
CALL pkg_order_engine_checkout(5,8,NULL,'CHK-8',@o7,@s);
CALL pkg_stock_reservation_reserve_order(@o7,0,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('C7 RARE x3 (warehouse 1 has exactly 3)', @s);
CALL pkg_order_engine_checkout(6,9,NULL,'CHK-9',@o8,@s);
CALL pkg_stock_reservation_reserve_order(@o8,0,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('C8 RARE x3 again (warehouse 2 has only 2)', @s);
CALL pkg_order_engine_checkout(6,10,NULL,'CHK-10',@o9,@s);
CALL pkg_stock_reservation_reserve_order(@o9,0,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('C9 RARE x2 (fits warehouse 2)', @s);
CALL pkg_order_engine_checkout(5,11,NULL,'CHK-11',@o10,@s);
CALL pkg_stock_reservation_reserve_order(@o10,0,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('C10 RARE x1 after all 5 are reserved', @s);
CALL pkg_order_engine_checkout(1,12,NULL,'CHK-12',@o11,@s);
CALL pkg_stock_reservation_reserve_order(@o11,0,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('C11 SHO-42 reserved before cancel (expect warehouse1 reserved 2)',
  (SELECT reserved FROM stock WHERE sku_id = 8 AND warehouse_id = 1));
CALL pkg_order_engine_cancel_order(@o11,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('C12 Cancel reserved order', @s);
CALL pkg_order_engine_cancel_order(@o11,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('C13 Cancel again (replay)', @s);
INSERT INTO test_result(scenario, outcome) VALUES ('C14 SHO-42 reserved after cancel (expect 1, released once)',
  (SELECT reserved FROM stock WHERE sku_id = 8 AND warehouse_id = 1));

/* ---- D. payment capture, timeout, retry, idempotency ---- */
CALL pkg_payment_orch_capture(@o1,'PAY-O1X',1.00,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('D1 Wrong payment amount', @s);
UPDATE gateway_sim SET gw_mode = 'TIMEOUT' WHERE id = 1;
CALL pkg_payment_orch_capture(@o1,'PAY-O1',(SELECT total FROM order_hdr WHERE order_id=@o1),@s);
INSERT INTO test_result(scenario, outcome) VALUES ('D2 Payment while gateway is timing out', @s);
INSERT INTO test_result(scenario, outcome) VALUES ('D3 Order stays RESERVED, 1 retry job queued',
  CONCAT((SELECT status FROM order_hdr WHERE order_id=@o1), ' / jobs ', (SELECT COUNT(*) FROM retry_queue WHERE status='PENDING')));
CALL pkg_payment_orch_capture(@o1,'PAY-O1',(SELECT total FROM order_hdr WHERE order_id=@o1),@s);
INSERT INTO test_result(scenario, outcome) VALUES ('D4 Client retries with the same key', @s);
UPDATE retry_queue SET next_attempt_at = NOW() WHERE status = 'PENDING';
CALL pkg_payment_orch_retry_worker(10,@d,@r,@x);
INSERT INTO test_result(scenario, outcome) VALUES ('D5 Worker, gateway still down', CONCAT('done=',@d,' retried=',@r,' dead=',@x));
UPDATE gateway_sim SET gw_mode = 'OK' WHERE id = 1;
UPDATE retry_queue SET next_attempt_at = NOW() WHERE status = 'PENDING';
CALL pkg_payment_orch_retry_worker(10,@d,@r,@x);
INSERT INTO test_result(scenario, outcome) VALUES ('D6 Worker, gateway recovered', CONCAT('done=',@d,' retried=',@r,' dead=',@x,' / order is ',(SELECT status FROM order_hdr WHERE order_id=@o1)));
CALL pkg_payment_orch_retry_worker(10,@d,@r,@x);
INSERT INTO test_result(scenario, outcome) VALUES ('D7 Worker again (nothing left)', CONCAT('done=',@d,' retried=',@r,' dead=',@x));
CALL pkg_payment_orch_capture(@o1,'PAY-O1',(SELECT total FROM order_hdr WHERE order_id=@o1),@s);
INSERT INTO test_result(scenario, outcome) VALUES ('D8 Same key after capture', @s);
INSERT INTO test_result(scenario, outcome) VALUES ('D9 Captured payments for order 1 (expect 1)', (SELECT COUNT(*) FROM payment WHERE order_id=@o1 AND status='CAPTURED'));

UPDATE gateway_sim SET gw_mode = 'TIMEOUT' WHERE id = 1;
CALL pkg_payment_orch_capture(@o3,'PAY-O3',(SELECT total FROM order_hdr WHERE order_id=@o3),@s);
UPDATE retry_queue SET next_attempt_at = NOW() WHERE status = 'PENDING';
CALL pkg_payment_orch_retry_worker(10,@d,@r,@x);
UPDATE retry_queue SET next_attempt_at = NOW() WHERE status = 'PENDING';
CALL pkg_payment_orch_retry_worker(10,@d,@r,@x);
INSERT INTO test_result(scenario, outcome) VALUES ('D10 Gateway never recovers: retries exhausted',
  CONCAT('dead=',@x,' / order ',(SELECT status FROM order_hdr WHERE order_id=@o3),' (',(SELECT cancel_reason FROM order_hdr WHERE order_id=@o3),
         ') / CHR-01 reserved ',(SELECT reserved FROM stock WHERE sku_id=7 AND warehouse_id=1),' (expect 2, only order 5)'));
UPDATE gateway_sim SET gw_mode = 'OK' WHERE id = 1;

UPDATE order_hdr SET reserve_expires_at = DATE_SUB(NOW(), INTERVAL 1 MINUTE) WHERE order_id = @o4;
CALL pkg_stock_reservation_expire_unpaid(@exp);
INSERT INTO test_result(scenario, outcome) VALUES ('D11 Unpaid reservation expires', CONCAT(@exp, ' expired / order ', (SELECT status FROM order_hdr WHERE order_id=@o4)));
CALL pkg_payment_orch_capture(@o4,'PAY-O4',(SELECT total FROM order_hdr WHERE order_id=@o4),@s);
INSERT INTO test_result(scenario, outcome) VALUES ('D12 Pay for an expired reservation', @s);
CALL pkg_payment_orch_capture(@o2,'PAY-O2',(SELECT total FROM order_hdr WHERE order_id=@o2),@s);
INSERT INTO test_result(scenario, outcome) VALUES ('D13 Pay order 2', @s);
CALL pkg_payment_orch_capture(@o5,'PAY-O5',(SELECT total FROM order_hdr WHERE order_id=@o5),@s);
INSERT INTO test_result(scenario, outcome) VALUES ('D14 Pay order 5', @s);

/* ---- E. state machine and aggregate rules ---- */
CALL sp_try('E1 NEW order jumps straight to SHIPPED', CONCAT('UPDATE order_hdr SET status=''SHIPPED'' WHERE order_id=', @o8));
CALL sp_try('E2 Cancelled order moves to REFUNDED', CONCAT('UPDATE order_hdr SET status=''REFUNDED'' WHERE order_id=', @o3));
CALL sp_try('E3 Ship more units than ordered', CONCAT('UPDATE order_line SET shipped_qty=99 WHERE order_id=', @o1, ' LIMIT 1'));
CALL sp_try('E4 Reserve more than on-hand stock', 'UPDATE stock SET reserved = on_hand + 1 WHERE sku_id = 9 AND warehouse_id = 1');

/* ---- F. split shipments ---- */
CALL pkg_order_engine_ship_seller(@o3,3,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('F1 Ship a cancelled order', @s);
CALL pkg_order_engine_ship_seller(@o1,1,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('F2 Order 1: ship seller 1 (partial shipment)', @s);
CALL pkg_order_engine_ship_seller(@o1,1,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('F3 Ship seller 1 again', @s);
CALL pkg_order_engine_ship_seller(@o1,2,@s);
CALL pkg_order_engine_ship_seller(@o1,3,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('F4 Order 1: sellers 2 and 3 ship, order complete', CONCAT(@s, ' / ', (SELECT COUNT(*) FROM shipment WHERE order_id=@o1), ' shipments'));
INSERT INTO test_result(scenario, outcome) VALUES ('F5 PHN-128 warehouse 1 after shipping (expect on_hand 11999, reserved 0)',
  (SELECT CONCAT('on_hand ', on_hand, ', reserved ', reserved) FROM stock WHERE sku_id=1 AND warehouse_id=1));
CALL pkg_order_engine_ship_seller(@o2,1,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('F6 Order 2: only seller 1 ships', @s);
CALL pkg_order_engine_ship_seller(@o5,3,@s);
CALL pkg_order_engine_ship_seller(@o5,2,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('F7 Order 5: both sellers ship', @s);

/* ---- S. first settlement (before any refund) ---- */
CALL pkg_seller_settlement_run(@run1,@n,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('S1 Settlement run 1', @s);
CALL pkg_seller_settlement_run(@run1b,@n,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('S2 Settlement run again at once', @s);

/* ---- G. partial and full refunds ---- */
SET @l_sku3 = (SELECT line_id FROM order_line WHERE order_id = @o1 AND sku_id = 3);
CALL pkg_return_flow_refund_line(@o1,@l_sku3,1,'RET-1',@s);
INSERT INTO test_result(scenario, outcome) VALUES ('G1 Partial refund: return 1 of 2 earbuds', @s);
CALL pkg_return_flow_refund_line(@o1,@l_sku3,1,'RET-1',@s);
INSERT INTO test_result(scenario, outcome) VALUES ('G2 Same return request again', @s);
CALL pkg_return_flow_refund_line(@o1,@l_sku3,2,'RET-2',@s);
INSERT INTO test_result(scenario, outcome) VALUES ('G3 Return 2 more (only 1 left)', @s);
CALL pkg_return_flow_refund_line(@o1,@l_sku3,1,'RET-3',@s);
INSERT INTO test_result(scenario, outcome) VALUES ('G4 Return the last earbud', @s);
INSERT INTO test_result(scenario, outcome) VALUES ('G5 Line refunds add up to the line value',
  CONCAT('refunded ', (SELECT refunded_amount FROM order_hdr WHERE order_id=@o1), ' / line value ', (SELECT line_net FROM order_line WHERE line_id=@l_sku3),
         ' / EAR-01 on_hand ', (SELECT on_hand FROM stock WHERE sku_id=3 AND warehouse_id=1), ' (expect 12000)'));
CALL pkg_return_flow_refund_line(@o2,(SELECT line_id FROM order_line WHERE order_id=@o2 AND sku_id=5),1,'RET-4',@s);
INSERT INTO test_result(scenario, outcome) VALUES ('G6 Return an item that was never shipped', @s);
CALL pkg_return_flow_refund_order(@o2,'FULL-2',@s);
INSERT INTO test_result(scenario, outcome) VALUES ('G7 Full refund of partly shipped order 2', @s);
INSERT INTO test_result(scenario, outcome) VALUES ('G8 Order 2 state and stock (PHN-256 on_hand 12000, JKT-L reserved 0)',
  CONCAT((SELECT status FROM order_hdr WHERE order_id=@o2), ' / PHN-256 on_hand ', (SELECT on_hand FROM stock WHERE sku_id=2 AND warehouse_id=1),
         ' / JKT-L reserved ', (SELECT reserved FROM stock WHERE sku_id=5 AND warehouse_id=1)));
CALL pkg_return_flow_refund_order(@o2,'FULL-2',@s);
INSERT INTO test_result(scenario, outcome) VALUES ('G9 Same full refund again', @s);
CALL pkg_return_flow_refund_order(@o2,'FULL-2B',@s);
INSERT INTO test_result(scenario, outcome) VALUES ('G10 Full refund with a new key', @s);
CALL pkg_return_flow_refund_order(@o4,'FULL-4',@s);
INSERT INTO test_result(scenario, outcome) VALUES ('G11 Refund a cancelled order', @s);
CALL pkg_seller_settlement_run(@run2,@n,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('S3 Settlement run 2 (refund adjustments only)', @s);
CALL pkg_seller_settlement_run(@run2b,@n,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('S4 Settlement run 3', @s);
INSERT INTO test_result(scenario, outcome) VALUES ('S5 Seller payout reconciliation',
  (SELECT GROUP_CONCAT(CONCAT(seller, '=', result) ORDER BY seller_id SEPARATOR ', ') FROM v_seller_recon));

/* ---- H. 100K order-line batch ---- */
SET @t0 = NOW(6);
INSERT INTO stg_order_line(batch_id, ext_order_ref, customer_id, sku_id, qty)
WITH RECURSIVE n AS (SELECT 1 AS i UNION ALL SELECT i + 1 FROM n WHERE i < 100000)
SELECT 1, CONCAT('B1-', LPAD(FLOOR((i - 1) / 4) + 1, 6, '0')), 1 + (FLOOR((i - 1) / 4) MOD 5),
       CASE WHEN i MOD 5000 = 0 THEN 9999 ELSE 1 + ((FLOOR((i - 1) / 4) + 2 * ((i - 1) MOD 4)) MOD 8) END,
       CASE WHEN i MOD 7777 = 0 THEN 0 ELSE 1 + (i MOD 3) END
  FROM n;
INSERT INTO test_result(scenario, outcome) VALUES ('H1 Staged order lines', (SELECT COUNT(*) FROM stg_order_line));
CALL pkg_order_engine_load_batch(1,10000,@bo,@bl,@be,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('H2 Load batch (bad rows logged, good rows loaded)',
  CONCAT(@s, ' / orders ', @bo, ' / ', ROUND(TIMESTAMPDIFF(MICROSECOND, @t0, NOW(6)) / 1000000, 1), ' sec so far'));
CALL pkg_order_engine_load_batch(1,10000,@bo2,@bl2,@be2,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('H3 Re-run the same batch (idempotent)', CONCAT('new lines this time = ', @bl2, ', orders still ', @bo2));
INSERT INTO test_result(scenario, outcome) VALUES ('H4 Order lines loaded in total (expect 100000 minus bad rows)',
  (SELECT COUNT(*) FROM order_line WHERE order_id IN (SELECT order_id FROM order_hdr WHERE idempotency_key LIKE 'B1-%')));
CALL pkg_stock_reservation_reserve_batch('B1-%',5000,@br,@bj,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('H5 Reserve the whole batch (stock is limited)',
  CONCAT(@s, ' / ', ROUND(TIMESTAMPDIFF(MICROSECOND, @t0, NOW(6)) / 1000000, 1), ' sec total'));
INSERT INTO test_result(scenario, outcome) VALUES ('H6 Oversold stock rows (expect 0)', (SELECT COUNT(*) FROM stock WHERE reserved > on_hand));
INSERT INTO test_result(scenario, outcome) VALUES ('H7 Reserved stock equals reserved order lines',
  (SELECT CONCAT('stock ', (SELECT SUM(reserved) FROM stock), ' / lines ',
          (SELECT SUM(qty - shipped_qty - cancelled_qty) FROM order_line WHERE warehouse_id IS NOT NULL),
          IF((SELECT SUM(reserved) FROM stock) = (SELECT SUM(qty - shipped_qty - cancelled_qty) FROM order_line WHERE warehouse_id IS NOT NULL), ' = OK', ' = MISMATCH'))));
INSERT INTO test_result(scenario, outcome) VALUES ('H8 Stock ledger matches stock (mismatching rows, expect 0)',
  (SELECT COUNT(*) FROM v_stock_integrity WHERE on_hand <> on_hand_from_ledger OR reserved <> reserved_from_ledger));
INSERT INTO test_result(scenario, outcome) VALUES ('H9 Batch orders by status',
  (SELECT GROUP_CONCAT(CONCAT(status, '=', c) ORDER BY status SEPARATOR ', ')
     FROM (SELECT status, COUNT(*) AS c FROM order_hdr WHERE idempotency_key LIKE 'B1-%' GROUP BY status) t));

/* ---- Z. two-session race demo orders (see header) ---- */
CALL pkg_order_engine_checkout(5,14,NULL,'CHK-RACE-1',@race1,@s);
CALL pkg_order_engine_checkout(6,15,NULL,'CHK-RACE-2',@race2,@s);
INSERT INTO test_result(scenario, outcome) VALUES ('Z1 Race demo: both orders want the LAST unit of LAST-01',
  CONCAT('X = ', @race1, ', Y = ', @race2, '  (see the header of this file)'));

/* ===================== 8. RESULTS (one tab each) ==================== */
SELECT test_id, scenario, outcome FROM test_result ORDER BY test_id;
SELECT * FROM v_seller_recon ORDER BY seller_id;
CALL pkg_seller_settlement_report(NULL);
SELECT s.sku_id, k.sku_code, s.warehouse_id, s.on_hand, s.reserved, s.on_hand - s.reserved AS available
  FROM stock s JOIN sku k ON k.sku_id = s.sku_id WHERE s.sku_id IN (1,2,3,5,7,8,9,10) ORDER BY s.sku_id, s.warehouse_id;
SELECT order_id, customer_id, promo_code, status, subtotal, discount, total, refunded_amount, cancel_reason
  FROM order_hdr WHERE idempotency_key NOT LIKE 'B1-%' ORDER BY order_id;
SELECT payment_id, order_id, idem_key, status, attempts, last_error FROM payment ORDER BY payment_id;
SELECT job_id, job_type, ref_id, status, attempts, last_error FROM retry_queue ORDER BY job_id;
SELECT return_id, order_id, line_id, qty, refund_amount, kind, idem_key FROM return_hdr ORDER BY return_id;
SELECT status, COUNT(*) AS orders, SUM(total) AS total_value FROM order_hdr GROUP BY status ORDER BY status;
SELECT exc_id, source_name, ref_id, error_no, error_msg FROM exception_log ORDER BY exc_id LIMIT 60;
