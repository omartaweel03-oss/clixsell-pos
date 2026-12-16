/**
 * "Product requests" (a cashier asks the store admin to add a product that is not in the catalogue).
 *
 * <p><b>Preparation only — not reachable by users.</b> This package holds the schema-free parts of the
 * design (field validation, status transitions and the permission matrix) so that they are reviewed and
 * tested before anything is stored. There is no controller, no table, no migration and no UI entry point.
 * Storing requests needs the V11 migration, which the project owner has NOT approved yet; nothing here
 * touches the database.
 *
 * <p>Rules carried by these classes: a cashier never creates a product and never enters a price or a
 * cost; AI suggestions are untrusted text the cashier reviews; a request of another store is reported as
 * "not found" (404), not "forbidden", so its existence is not revealed.
 */
package com.clixsell.pos.productrequest;
