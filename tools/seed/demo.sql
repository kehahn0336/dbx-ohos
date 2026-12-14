PRAGMA foreign_keys=OFF;
DROP VIEW IF EXISTS v_order_totals;
DROP INDEX IF EXISTS idx_ai_configs_default;
DROP INDEX IF EXISTS idx_ai_runs_conversation_status;
DROP INDEX IF EXISTS idx_mq_token_records_connection_subject;
DROP INDEX IF EXISTS idx_mq_token_records_fingerprint;
DROP INDEX IF EXISTS idx_schema_cache_owner_lru;
DROP INDEX IF EXISTS idx_schema_cache_updated_at_ms;
DROP INDEX IF EXISTS idx_orders_customer;
DROP INDEX IF EXISTS idx_items_order;
DROP INDEX IF EXISTS idx_items_product;
DROP TABLE IF EXISTS ai_config;
DROP TABLE IF EXISTS ai_configs;
DROP TABLE IF EXISTS ai_conversations;
DROP TABLE IF EXISTS ai_provider_configs;
DROP TABLE IF EXISTS ai_runs;
DROP TABLE IF EXISTS app_settings;
DROP TABLE IF EXISTS app_state;
DROP TABLE IF EXISTS connection_secrets;
DROP TABLE IF EXISTS connections;
DROP TABLE IF EXISTS history;
DROP TABLE IF EXISTS mq_token_records;
DROP TABLE IF EXISTS prompt_templates;
DROP TABLE IF EXISTS saved_sql_files;
DROP TABLE IF EXISTS saved_sql_folders;
DROP TABLE IF EXISTS schema_cache;
DROP TABLE IF EXISTS sidebar_layout;
DROP TABLE IF EXISTS state_store;
DROP TABLE IF EXISTS tab_runtime_cache;
DROP TABLE IF EXISTS tunnel_profiles;
DROP TABLE IF EXISTS order_items;
DROP TABLE IF EXISTS orders;
DROP TABLE IF EXISTS products;
DROP TABLE IF EXISTS customers;
CREATE TABLE customers(
  id INTEGER PRIMARY KEY,
  name TEXT NOT NULL,
  email TEXT UNIQUE,
  city TEXT,
  tier TEXT NOT NULL DEFAULT 'basic',
  created_at TEXT NOT NULL
);
CREATE TABLE products(
  id INTEGER PRIMARY KEY,
  sku TEXT NOT NULL UNIQUE,
  name TEXT NOT NULL,
  price_cents INTEGER NOT NULL CHECK(price_cents >= 0),
  stock INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE orders(
  id INTEGER PRIMARY KEY,
  customer_id INTEGER NOT NULL REFERENCES customers(id) ON DELETE CASCADE,
  status TEXT NOT NULL,
  total_cents INTEGER NOT NULL,
  ordered_at TEXT NOT NULL,
  note TEXT
);
CREATE TABLE order_items(
  id INTEGER PRIMARY KEY,
  order_id INTEGER NOT NULL REFERENCES orders(id) ON DELETE CASCADE,
  product_id INTEGER NOT NULL REFERENCES products(id),
  qty INTEGER NOT NULL CHECK(qty > 0),
  unit_cents INTEGER NOT NULL
);
CREATE INDEX idx_orders_customer ON orders(customer_id);
CREATE INDEX idx_items_order ON order_items(order_id);
CREATE INDEX idx_items_product ON order_items(product_id);
INSERT INTO customers(name,email,city,tier,created_at) VALUES ('张伟','zhangwei@example.com','深圳','gold','2026-01-04'),('李娜','lina@example.com','杭州','basic','2026-01-19'),('王强','wangqiang@example.com','成都','gold','2026-02-02'),('刘洋','liuyang@example.com','北京','basic','2026-02-21'),('陈静','chenjing@example.com','上海','platinum','2026-03-05'),('赵磊','zhaolei@example.com','武汉','basic','2026-03-28'),('孙悦','sunyue@example.com','西安','gold','2026-04-11'),('周敏','zhoumin@example.com','南京','basic','2026-05-07');
INSERT INTO products(sku,name,price_cents,stock) VALUES ('SKU-1001','机械键盘 87 键',39900,42),('SKU-1002','静音鼠标',12900,180),('SKU-1003','27 寸 4K 显示器',219900,15),('SKU-1004','USB-C 扩展坞',25900,63),('SKU-1005','人体工学椅',129900,8),('SKU-1006','降噪耳机',89900,0),('SKU-1007','笔记本支架',9900,220),('SKU-1008','2TB 移动固态硬盘',74900,27);
INSERT INTO order_items(order_id,product_id,qty,unit_cents) VALUES (1,4,1,25900),(1,3,2,219900),(2,7,1,9900),(2,6,3,89900),(2,1,1,39900),(3,3,3,219900),(3,6,2,89900),(3,4,1,25900),(4,5,3,129900),(4,2,3,12900),(5,4,2,25900),(5,8,1,74900),(5,5,1,129900),(6,2,1,12900),(7,1,2,39900),(8,8,1,74900),(8,7,3,9900),(9,5,3,129900),(10,5,3,129900),(11,5,1,129900),(11,7,2,9900),(12,7,2,9900),(13,8,3,74900),(14,6,1,89900),(15,7,2,9900),(16,1,1,39900),(16,5,2,129900);
INSERT INTO orders(customer_id,status,total_cents,ordered_at,note) VALUES (3,'shipped',465700,'2026-09-17T06:41:00Z',NULL),(4,'refunded',319500,'2026-05-10T00:31:00Z',NULL),(1,'refunded',865400,'2026-06-02T12:32:00Z',NULL),(4,'shipped',428400,'2026-05-02T08:01:00Z',NULL),(5,'paid',256600,'2026-05-27T02:10:00Z',NULL),(7,'paid',12900,'2026-05-19T12:35:00Z','客户要求工作日送达'),(8,'pending',79800,'2026-08-15T04:24:00Z',NULL),(5,'paid',104600,'2026-06-28T17:23:00Z',NULL),(6,'paid',389700,'2026-07-09T09:05:00Z',NULL),(2,'completed',389700,'2026-09-06T21:17:00Z',NULL),(6,'pending',149700,'2026-09-08T19:32:00Z',NULL),(2,'paid',19800,'2026-05-05T23:18:00Z','客户要求工作日送达'),(5,'shipped',224700,'2026-06-15T17:26:00Z',NULL),(5,'paid',89900,'2026-08-18T15:00:00Z','客户要求工作日送达'),(3,'paid',19800,'2026-05-23T03:51:00Z',NULL),(2,'paid',299700,'2026-09-15T06:58:00Z','客户要求工作日送达');
CREATE VIEW v_order_totals AS
  SELECT o.id AS order_id, c.name AS customer, o.status,
         COALESCE(SUM(i.qty * i.unit_cents), 0) AS computed_cents
  FROM orders o
  JOIN customers c ON c.id = o.customer_id
  LEFT JOIN order_items i ON i.order_id = o.id
  GROUP BY o.id;
VACUUM;
