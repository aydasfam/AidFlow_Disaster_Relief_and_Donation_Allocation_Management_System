"""
AidFlow - Disaster Relief & Donation Allocation Management System
Client application for the Database Systems I final project (Lab 3).

Run with:   streamlit run app.py
Needs:      a MySQL server with the `aidflow` database (see /sql).

Final-state rules applied in this client (see the report, section 4):
  * Allocation status semantics are defined ONCE below and used everywhere:
      Proposed  -> tentative, not counted as allocated, does not reserve stock (BR-24)
      Approved  -> confirmed, counted as allocated and reserves stock
      Shipped   -> confirmed, counted as allocated, stock already left via an OUT movement
      Cancelled -> ignored in every calculation
  * Allocations and ShipmentItems no longer store item_id. The item is always
    derived through Allocations.need_id -> UrgentNeeds.item_id (BR-26, BR-27).
  * An allocation can be on at most one shipment line (UNIQUE(allocation_id), BR-10).
  * Need status is derived from DISTRIBUTED quantity only; a manually Closed
    need is never changed automatically (BR-20).
  * Distribution can only use a Distribution task of the same disaster area
    and a Delivered shipment (BR-21, BR-22, BR-23).
  * Notifications are simulated: the app records them but does not send SMS/e-mail.
"""
import os
from collections import defaultdict
from contextlib import contextmanager
from decimal import Decimal

import mysql.connector
import pandas as pd
import streamlit as st
from mysql.connector import Error

st.set_page_config(page_title="AidFlow", page_icon="📦", layout="wide")

# ---------------------------------------------------------------------------
# Shared business-rule definitions (one source of truth for the whole app)
# ---------------------------------------------------------------------------
CONFIRMED_ALLOCATION_STATUSES = ("Approved", "Shipped")   # BR-24: Proposed is NOT confirmed
CONFIRMED_SQL = "('Approved','Shipped')"
OPEN_NEED_STATUSES = ("Open", "PartiallyFulfilled")
OPEN_NEED_SQL = "('Open','PartiallyFulfilled')"
OPEN_TASK_SQL = "('Planned','InProgress')"

NEED_STATUS_HELP = (
    "**Open** – nothing distributed yet · "
    "**PartiallyFulfilled** – some quantity distributed, less than requested · "
    "**Fulfilled** – distributed quantity ≥ requested quantity · "
    "**Closed** – closed manually by a coordinator; automatic updates never change it."
)

# ---------------------------------------------------------------------------
# Database helpers
# ---------------------------------------------------------------------------
DB_HOST = os.getenv("AIDFLOW_DB_HOST", "localhost")
DB_PORT = int(os.getenv("AIDFLOW_DB_PORT", "3306"))
DB_USER = os.getenv("AIDFLOW_DB_USER", "root")
DB_NAME = os.getenv("AIDFLOW_DB_NAME", "aidflow")


def get_connection():
    """Open a new connection. The password is never stored in the code:
    it comes from the AIDFLOW_DB_PASSWORD variable or from the login form."""
    return mysql.connector.connect(
        host=DB_HOST,
        port=DB_PORT,
        user=DB_USER,
        password=st.session_state["db_password"],
        database=DB_NAME,
    )


def query(sql, params=None):
    """Run a SELECT and return the rows as a DataFrame."""
    conn = get_connection()
    try:
        cur = conn.cursor(dictionary=True)
        cur.execute(sql, params or ())
        rows = cur.fetchall()
    finally:
        conn.close()
    for row in rows:
        for key, value in row.items():
            if isinstance(value, Decimal):
                row[key] = float(value)
    return pd.DataFrame(rows)


def execute(sql, params=None):
    """Run one INSERT / UPDATE / DELETE and commit it."""
    conn = get_connection()
    try:
        cur = conn.cursor()
        cur.execute(sql, params or ())
        conn.commit()
        return cur.lastrowid
    finally:
        conn.close()


@contextmanager
def transaction():
    """Several statements as ONE unit: COMMIT if all succeed, ROLLBACK if any fails."""
    conn = get_connection()
    try:
        conn.start_transaction()
        cur = conn.cursor(dictionary=True)
        yield cur
        conn.commit()
    except Exception:
        conn.rollback()
        raise
    finally:
        conn.close()


class RuleError(Exception):
    """A business rule checked by the application (not by a DB constraint)."""


MYSQL_ERRORS = {
    1062: "Duplicate entry: this record already exists (UNIQUE constraint). "
          "For shipments: an allocation can be on only one shipment (BR-10).",
    1451: "Cannot delete or update: other records still reference this row "
          "(FOREIGN KEY, ON DELETE RESTRICT). History is kept, not deleted.",
    1452: "The referenced record does not exist (FOREIGN KEY constraint).",
    3819: "The value breaks a CHECK constraint (for example quantity must be "
          "greater than 0, or a status is not in the allowed list).",
    1048: "A required field is empty (NOT NULL constraint).",
    1644: "The database rejected the operation because it breaks a business rule.",
}


def show_error(err):
    """Catch MySQL errors and show the error code with a readable message."""
    if isinstance(err, RuleError):
        st.error(f"Business rule: {err}")
    elif isinstance(err, Error):
        friendly = MYSQL_ERRORS.get(err.errno, "Database error.")
        st.error(f"MySQL Error {err.errno}: {friendly}")
        st.caption(f"Server message: {err.msg}")
    else:
        st.error(f"Unexpected error: {err}")


def flash(message):
    """Keep a success message so it is still visible after the page reloads."""
    st.session_state["flash"] = message
    st.rerun()


def table(df):
    if df.empty:
        st.info("No records.")
    else:
        st.dataframe(df, hide_index=True, width="stretch")


def options(sql, label_col, id_col, params=None):
    """Return {label: id} for a select box."""
    df = query(sql, params)
    if df.empty:
        return {}
    return {str(row[label_col]): int(row[id_col]) for _, row in df.iterrows()}


def text_or_none(value):
    value = (value or "").strip()
    return value or None


# ---------------------------------------------------------------------------
# Privacy: contact details are masked in lists unless the user asks to see them
# ---------------------------------------------------------------------------
def mask_phone(value):
    if not value or not isinstance(value, str):
        return value
    if len(value) <= 4:
        return "*" * len(value)
    return value[:3] + "*" * (len(value) - 5) + value[-2:]


def mask_email(value):
    if not value or not isinstance(value, str) or "@" not in value:
        return value
    local, _, domain = value.partition("@")
    return f"{local[:1]}***@{domain}"


def privacy(df):
    """Mask phone/email columns unless 'Show contact details' is on."""
    if df.empty or st.session_state.get("show_contacts"):
        return df
    df = df.copy()
    if "phone" in df.columns:
        df["phone"] = df["phone"].map(mask_phone)
    if "email" in df.columns:
        df["email"] = df["email"].map(mask_email)
    return df


# ---------------------------------------------------------------------------
# Business-rule helpers used inside transactions
# ---------------------------------------------------------------------------
def lock_need_and_item(cur, need_id):
    """Lock the need row and its item row until COMMIT / ROLLBACK, so two
    coordinators cannot commit the same need or the same stock at once."""
    cur.execute("SELECT need_id, item_id, requested_quantity, status FROM UrgentNeeds "
                "WHERE need_id=%s FOR UPDATE", (need_id,))
    need = cur.fetchone()
    if need is None:
        raise RuleError("This need does not exist.")
    cur.execute("SELECT item_id FROM InventoryItems WHERE item_id=%s FOR UPDATE", (need["item_id"],))
    cur.fetchone()
    return need


def confirmed_allocated(cur, need_id):
    """Approved + Shipped allocations of a need (Proposed and Cancelled excluded)."""
    cur.execute(f"SELECT COALESCE(SUM(allocated_quantity),0) AS total FROM Allocations "
                f"WHERE need_id=%s AND status IN {CONFIRMED_SQL}", (need_id,))
    return cur.fetchone()["total"]


def available_stock(cur, item_id):
    cur.execute("SELECT available FROM v_stock WHERE item_id=%s", (item_id,))
    row = cur.fetchone()
    return row["available"] if row else Decimal("0")


def derived_need_status(requested, distributed):
    if distributed <= 0:
        return "Open"
    if distributed >= requested:
        return "Fulfilled"
    return "PartiallyFulfilled"


def recalc_need_status(cur, need_id):
    """Recalculate a need's status from DistributionRecords (BR-20).
    A manually Closed need is left unchanged."""
    cur.execute("SELECT requested_quantity, status FROM UrgentNeeds WHERE need_id=%s FOR UPDATE",
                (need_id,))
    need = cur.fetchone()
    if need["status"] == "Closed":
        return "Closed"
    cur.execute(
        "SELECT COALESCE(SUM(dr.quantity_distributed),0) AS total "
        "FROM DistributionRecords dr "
        "JOIN ShipmentItems si ON si.shipment_item_id = dr.shipment_item_id "
        "JOIN Allocations a ON a.allocation_id = si.allocation_id "
        "WHERE a.need_id=%s", (need_id,))
    distributed = cur.fetchone()["total"]
    new_status = derived_need_status(need["requested_quantity"], distributed)
    if new_status != need["status"]:
        cur.execute("UPDATE UrgentNeeds SET status=%s WHERE need_id=%s", (new_status, need_id))
    return new_status


# ---------------------------------------------------------------------------
# Login (database password)
# ---------------------------------------------------------------------------
if "db_password" not in st.session_state:
    env_password = os.getenv("AIDFLOW_DB_PASSWORD")
    if env_password is not None:
        st.session_state["db_password"] = env_password
    else:
        st.title("📦 AidFlow")
        st.write(f"Connect to MySQL as **{DB_USER}@{DB_HOST}:{DB_PORT}**, database **{DB_NAME}**.")
        with st.form("login"):
            password = st.text_input("MySQL password", type="password")
            if st.form_submit_button("Connect"):
                st.session_state["db_password"] = password
                try:
                    get_connection().close()
                    st.rerun()
                except Error as err:
                    del st.session_state["db_password"]
                    st.error(f"Could not connect. MySQL Error {err.errno}: {err.msg}")
        st.stop()

# ---------------------------------------------------------------------------
# Navigation
# ---------------------------------------------------------------------------
PAGES = [
    "Dashboard",
    "Donors",
    "Donations",
    "Disaster Areas",
    "Urgent Needs",
    "Allocations",
    "Shipments",
    "Volunteers",
    "Volunteer Calls",
    "Distribution",
]
st.sidebar.title("📦 AidFlow")
page = st.sidebar.radio("Menu", PAGES)
st.sidebar.toggle("Show contact details", key="show_contacts",
                  help="Phone numbers and e-mails are masked by default (KVKK/GDPR data minimisation).")
st.sidebar.caption(f"Connected: {DB_USER}@{DB_HOST}:{DB_PORT}/{DB_NAME}")

if "flash" in st.session_state:
    st.success(st.session_state.pop("flash"))

# ---------------------------------------------------------------------------
# Dashboard (READ)
# ---------------------------------------------------------------------------
if page == "Dashboard":
    st.title("Dashboard")
    try:
        stock = query("SELECT item_name, default_unit, on_hand, reserved, available "
                      "FROM v_stock ORDER BY item_name")
        needs = query(
            "SELECT need_id, incident_name, district_name, item_name, priority, status, "
            "requested_quantity, allocated, distributed, remaining "
            "FROM v_unmet_needs WHERE remaining > 0 AND status <> 'Closed' "
            "ORDER BY FIELD(priority,'Critical','High','Medium','Low'), remaining DESC")
        counts = query(
            "SELECT (SELECT COUNT(*) FROM Donations WHERE status='Received') AS donations, "
            "(SELECT COUNT(*) FROM DisasterAreas WHERE status='Active') AS areas, "
            "(SELECT COUNT(*) FROM Volunteers WHERE registration_status='Active') AS volunteers, "
            "(SELECT COUNT(*) FROM Shipments WHERE shipment_status='Dispatched') AS on_the_way, "
            "(SELECT COUNT(*) FROM Allocations WHERE status='Proposed') AS proposed")
        c1, c2, c3, c4, c5 = st.columns(5)
        c1.metric("Donations received", int(counts.loc[0, "donations"]))
        c2.metric("Active disaster areas", int(counts.loc[0, "areas"]))
        c3.metric("Active volunteers", int(counts.loc[0, "volunteers"]),
                  help="Only volunteers with registration_status = 'Active' (BR-28).")
        c4.metric("Shipments on the way", int(counts.loc[0, "on_the_way"]))
        c5.metric("Allocations waiting approval", int(counts.loc[0, "proposed"]),
                  help="Proposed allocations do not reserve stock (BR-24).")

        st.subheader("Central stock")
        st.caption("Calculated from StockMovements: on hand = IN + ADJUST_IN − OUT − ADJUST_OUT; "
                   "reserved = Approved allocations not yet shipped (Proposed excluded); "
                   "available = on hand − reserved.")
        if not stock.empty:
            st.bar_chart(stock.set_index("item_name")[["available", "reserved"]], stack=True)
        table(stock)

        st.subheader("Unmet needs")
        st.caption("allocated = Approved + Shipped allocations. remaining = requested − distributed: "
                   "a need is met only by goods actually distributed to people (BR-20).")
        table(needs)
    except Error as err:
        show_error(err)

# ---------------------------------------------------------------------------
# Donors (full CRUD)
# ---------------------------------------------------------------------------
elif page == "Donors":
    st.title("Donors")
    tab_list, tab_totals, tab_add, tab_edit, tab_delete = st.tabs(
        ["List", "Contributions by item", "Add", "Edit", "Delete"])
    try:
        donors = query("SELECT donor_id, donor_type, full_name, phone, email FROM Donors ORDER BY donor_id")
    except Error as err:
        show_error(err)
        st.stop()
    donor_options = {f"#{r.donor_id} {r.full_name}": int(r.donor_id) for r in donors.itertuples()}

    with tab_list:
        table(privacy(donors))

    with tab_totals:
        st.caption("Quantities are grouped by donor AND item, so different goods are never added together.")
        try:
            table(query(
                "SELECT dn.donor_id, dn.full_name AS donor, i.item_name, i.default_unit AS unit, "
                "SUM(di.quantity) AS total_quantity, COUNT(DISTINCT d.donation_id) AS donations "
                "FROM Donors dn "
                "JOIN Donations d ON d.donor_id = dn.donor_id "
                "JOIN DonationItems di ON di.donation_id = d.donation_id "
                "JOIN InventoryItems i ON i.item_id = di.item_id "
                "GROUP BY dn.donor_id, dn.full_name, i.item_id, i.item_name, i.default_unit "
                "ORDER BY dn.full_name, i.item_name"))
        except Error as err:
            show_error(err)

    with tab_add:
        with st.form("donor_add", clear_on_submit=True):
            donor_type = st.selectbox("Type", ["Individual", "Organization"])
            full_name = st.text_input("Full name / organization name")
            phone = st.text_input("Phone (optional)")
            email = st.text_input("E-mail (optional)")
            if st.form_submit_button("Add donor"):
                try:
                    execute("INSERT INTO Donors (donor_type, full_name, phone, email) VALUES (%s,%s,%s,%s)",
                            (donor_type, text_or_none(full_name), text_or_none(phone), text_or_none(email)))
                    flash("Donor added.")
                except Error as err:
                    show_error(err)

    with tab_edit:
        if donor_options:
            chosen = st.selectbox("Donor", list(donor_options), key="donor_edit_pick")
            row = donors[donors.donor_id == donor_options[chosen]].iloc[0]
            with st.form("donor_edit"):
                donor_type = st.selectbox("Type", ["Individual", "Organization"],
                                          index=0 if row.donor_type == "Individual" else 1)
                full_name = st.text_input("Full name", value=row.full_name)
                phone = st.text_input("Phone", value=row.phone or "")
                email = st.text_input("E-mail", value=row.email or "")
                if st.form_submit_button("Save changes"):
                    try:
                        execute("UPDATE Donors SET donor_type=%s, full_name=%s, phone=%s, email=%s WHERE donor_id=%s",
                                (donor_type, text_or_none(full_name), text_or_none(phone),
                                 text_or_none(email), int(row.donor_id)))
                        flash("Donor updated.")
                    except Error as err:
                        show_error(err)
        else:
            st.info("No donors yet.")

    with tab_delete:
        st.caption("A donor that already has donations cannot be deleted (Error 1451).")
        if donor_options:
            chosen = st.selectbox("Donor", list(donor_options), key="donor_delete_pick")
            if st.button("Delete donor"):
                try:
                    execute("DELETE FROM Donors WHERE donor_id=%s", (donor_options[chosen],))
                    flash("Donor deleted.")
                except Error as err:
                    show_error(err)

# ---------------------------------------------------------------------------
# Donations (CREATE in one transaction + READ)
# ---------------------------------------------------------------------------
elif page == "Donations":
    st.title("Donations")
    tab_list, tab_add = st.tabs(["List", "Receive a donation"])
    try:
        with tab_list:
            table(query(
                "SELECT d.donation_id, dn.full_name AS donor, d.received_at, d.received_by, "
                "i.item_name, di.quantity, i.default_unit AS unit, di.item_condition, "
                "IF(sm.movement_id IS NULL, 'No', 'Yes') AS added_to_stock "
                "FROM Donations d "
                "JOIN Donors dn ON dn.donor_id = d.donor_id "
                "JOIN DonationItems di ON di.donation_id = d.donation_id "
                "JOIN InventoryItems i ON i.item_id = di.item_id "
                "LEFT JOIN StockMovements sm ON sm.donation_item_id = di.donation_item_id "
                "ORDER BY d.donation_id DESC, di.donation_item_id"))

        with tab_add:
            donor_options = options("SELECT donor_id, CONCAT('#', donor_id, ' ', full_name) AS label "
                                    "FROM Donors ORDER BY full_name", "label", "donor_id")
            item_options = options("SELECT item_id, CONCAT(item_name, ' (', default_unit, ')') AS label "
                                   "FROM InventoryItems WHERE is_active ORDER BY item_name", "label", "item_id")
            st.caption("Creates the donation, its item line and the incoming stock movement in ONE "
                       "transaction. Damaged or expired goods are recorded but do not enter stock (BR-04).")
            with st.form("donation_add", clear_on_submit=True):
                donor = st.selectbox("Donor", list(donor_options))
                received_by = st.text_input("Received by (staff name)")
                item = st.selectbox("Item", list(item_options))
                quantity = st.number_input("Quantity", min_value=0.0, step=1.0, value=1.0)
                condition = st.selectbox("Condition", ["New", "Good", "Damaged", "Expired"])
                if st.form_submit_button("Save donation"):
                    try:
                        with transaction() as cur:
                            cur.execute("INSERT INTO Donations (donor_id, received_by) VALUES (%s,%s)",
                                        (donor_options[donor], text_or_none(received_by)))
                            donation_id = cur.lastrowid
                            cur.execute("INSERT INTO DonationItems (donation_id, item_id, quantity, item_condition) "
                                        "VALUES (%s,%s,%s,%s)",
                                        (donation_id, item_options[item], quantity, condition))
                            donation_item_id = cur.lastrowid
                            if condition in ("New", "Good"):
                                cur.execute("INSERT INTO StockMovements (item_id, movement_type, quantity, donation_item_id) "
                                            "VALUES (%s,'IN',%s,%s)",
                                            (item_options[item], quantity, donation_item_id))
                        flash(f"Donation #{donation_id} saved.")
                    except (Error, RuleError) as err:
                        show_error(err)
    except Error as err:
        show_error(err)

# ---------------------------------------------------------------------------
# Volunteers (full CRUD)
# ---------------------------------------------------------------------------
elif page == "Volunteers":
    st.title("Volunteers")
    tab_list, tab_add, tab_edit, tab_delete = st.tabs(["List", "Register", "Edit", "Delete"])
    try:
        volunteers = query(
            "SELECT v.volunteer_id, v.full_name, d.district_name, v.district_id, v.phone, v.email, "
            "v.skills, v.registration_status "
            "FROM Volunteers v JOIN Districts d ON d.district_id = v.district_id ORDER BY v.volunteer_id")
        district_options = options("SELECT district_id, CONCAT(district_name, ' / ', city) AS label "
                                   "FROM Districts ORDER BY district_name", "label", "district_id")
    except Error as err:
        show_error(err)
        st.stop()
    volunteer_options = {f"#{r.volunteer_id} {r.full_name}": int(r.volunteer_id) for r in volunteers.itertuples()}

    with tab_list:
        if not volunteers.empty:
            active = int((volunteers.registration_status == "Active").sum())
            st.caption(f"{active} active of {len(volunteers)} registered volunteers. "
                       "Only active volunteers are counted as available (BR-28).")
        table(privacy(volunteers.drop(columns=["district_id"]) if not volunteers.empty else volunteers))

    with tab_add:
        st.caption("Two volunteers cannot share the same e-mail (Error 1062).")
        with st.form("volunteer_add", clear_on_submit=True):
            full_name = st.text_input("Full name")
            district = st.selectbox("District", list(district_options))
            phone = st.text_input("Phone")
            email = st.text_input("E-mail (optional)")
            skills = st.text_input("Skills (optional)")
            if st.form_submit_button("Register volunteer"):
                try:
                    execute("INSERT INTO Volunteers (district_id, full_name, phone, email, skills) "
                            "VALUES (%s,%s,%s,%s,%s)",
                            (district_options[district], text_or_none(full_name), text_or_none(phone),
                             text_or_none(email), text_or_none(skills)))
                    flash("Volunteer registered.")
                except Error as err:
                    show_error(err)

    with tab_edit:
        if volunteer_options:
            chosen = st.selectbox("Volunteer", list(volunteer_options), key="vol_edit_pick")
            row = volunteers[volunteers.volunteer_id == volunteer_options[chosen]].iloc[0]
            district_labels = list(district_options)
            current = [k for k, v in district_options.items() if v == int(row.district_id)][0]
            with st.form("volunteer_edit"):
                full_name = st.text_input("Full name", value=row.full_name)
                district = st.selectbox("District", district_labels, index=district_labels.index(current))
                phone = st.text_input("Phone", value=row.phone)
                email = st.text_input("E-mail", value=row.email or "")
                skills = st.text_input("Skills", value=row.skills or "")
                status = st.selectbox("Registration status", ["Active", "Inactive"],
                                      index=0 if row.registration_status == "Active" else 1)
                if st.form_submit_button("Save changes"):
                    try:
                        execute("UPDATE Volunteers SET district_id=%s, full_name=%s, phone=%s, email=%s, "
                                "skills=%s, registration_status=%s WHERE volunteer_id=%s",
                                (district_options[district], text_or_none(full_name), text_or_none(phone),
                                 text_or_none(email), text_or_none(skills), status, int(row.volunteer_id)))
                        flash("Volunteer updated.")
                    except Error as err:
                        show_error(err)
        else:
            st.info("No volunteers yet.")

    with tab_delete:
        st.caption("A volunteer with notifications, responses or assignments cannot be deleted "
                   "(Error 1451). Set the status to Inactive instead.")
        if volunteer_options:
            chosen = st.selectbox("Volunteer", list(volunteer_options), key="vol_delete_pick")
            if st.button("Delete volunteer"):
                try:
                    execute("DELETE FROM Volunteers WHERE volunteer_id=%s", (volunteer_options[chosen],))
                    flash("Volunteer deleted.")
                except Error as err:
                    show_error(err)

# ---------------------------------------------------------------------------
# Urgent needs (CREATE, READ, UPDATE)
# ---------------------------------------------------------------------------
elif page == "Urgent Needs":
    st.title("Urgent Needs")
    tab_list, tab_add, tab_edit = st.tabs(["List", "Report a need", "Edit"])
    try:
        needs = query(
            "SELECT n.need_id, da.incident_name, i.item_name, n.requested_quantity, n.unit, "
            "u.allocated, u.distributed, n.priority, n.status, n.created_at "
            "FROM UrgentNeeds n "
            "JOIN DisasterAreas da ON da.disaster_area_id = n.disaster_area_id "
            "JOIN InventoryItems i ON i.item_id = n.item_id "
            "LEFT JOIN v_unmet_needs u ON u.need_id = n.need_id "
            "ORDER BY n.need_id DESC")
        area_options = options("SELECT disaster_area_id, CONCAT('#', disaster_area_id, ' ', incident_name) AS label "
                               "FROM DisasterAreas WHERE status='Active' ORDER BY disaster_area_id",
                               "label", "disaster_area_id")
        items = query("SELECT item_id, item_name, default_unit FROM InventoryItems WHERE is_active ORDER BY item_name")
    except Error as err:
        show_error(err)
        st.stop()
    priorities = ["Low", "Medium", "High", "Critical"]

    with tab_list:
        st.caption(NEED_STATUS_HELP)
        table(needs)

    with tab_add:
        with st.form("need_add", clear_on_submit=True):
            area = st.selectbox("Disaster area", list(area_options))
            item_name = st.selectbox("Item", list(items.item_name) if not items.empty else [])
            quantity = st.number_input("Requested quantity", min_value=0.0, step=1.0, value=1.0)
            priority = st.selectbox("Priority", priorities, index=1)
            if st.form_submit_button("Save need"):
                try:
                    item = items[items.item_name == item_name].iloc[0]
                    execute("INSERT INTO UrgentNeeds (disaster_area_id, item_id, requested_quantity, unit, priority) "
                            "VALUES (%s,%s,%s,%s,%s)",
                            (area_options[area], int(item.item_id), quantity, item.default_unit, priority))
                    flash("Urgent need saved.")
                except Error as err:
                    show_error(err)

    with tab_edit:
        st.caption("The status is calculated from the distributed quantity. A coordinator can only close "
                   "a need manually (or reopen it, which recalculates the status).")
        if not needs.empty:
            need_options = {f"#{r.need_id} {r.item_name} - {r.incident_name} ({r.status})": int(r.need_id)
                            for r in needs.itertuples()}
            chosen = st.selectbox("Need", list(need_options))
            row = needs[needs.need_id == need_options[chosen]].iloc[0]
            status_modes = ["Automatic (from distributed quantity)", "Closed (manual)"]
            with st.form("need_edit"):
                quantity = st.number_input("Requested quantity", min_value=0.0, step=1.0,
                                           value=float(row.requested_quantity))
                priority = st.selectbox("Priority", priorities, index=priorities.index(row.priority))
                mode = st.radio("Status", status_modes, index=1 if row.status == "Closed" else 0)
                if st.form_submit_button("Save changes"):
                    need_id = int(row.need_id)
                    try:
                        with transaction() as cur:
                            lock_need_and_item(cur, need_id)
                            qty = Decimal(str(quantity))
                            already = confirmed_allocated(cur, need_id)
                            if qty < already:
                                raise RuleError(f"{already} is already allocated (Approved/Shipped) to this "
                                                "need; the requested quantity cannot be lower (BR-08).")
                            manual_closed = mode == status_modes[1]
                            cur.execute("UPDATE UrgentNeeds SET requested_quantity=%s, priority=%s, status=%s "
                                        "WHERE need_id=%s",
                                        (qty, priority, "Closed" if manual_closed else "Open", need_id))
                            new_status = recalc_need_status(cur, need_id)
                        flash(f"Need #{need_id} updated. Status: {new_status}.")
                    except (Error, RuleError) as err:
                        show_error(err)
        else:
            st.info("No needs yet.")

# ---------------------------------------------------------------------------
# Allocations (propose / approve / cancel, transaction + SELECT ... FOR UPDATE)
# ---------------------------------------------------------------------------
elif page == "Allocations":
    st.title("Allocations")
    tab_list, tab_add, tab_approve, tab_cancel = st.tabs(
        ["List", "Allocate stock", "Approve proposed", "Cancel"])
    try:
        allocations = query(
            "SELECT a.allocation_id, a.need_id, da.incident_name, i.item_name, a.allocated_quantity, "
            "a.status, a.allocated_at, a.approved_by "
            "FROM Allocations a "
            "JOIN UrgentNeeds n ON n.need_id = a.need_id "
            "JOIN DisasterAreas da ON da.disaster_area_id = n.disaster_area_id "
            "JOIN InventoryItems i ON i.item_id = n.item_id ORDER BY a.allocation_id DESC")
        open_needs = query(
            "SELECT u.need_id, u.item_name, u.incident_name, u.priority, u.requested_quantity, u.allocated, "
            "u.requested_quantity - u.allocated AS not_allocated, s.available "
            "FROM v_unmet_needs u "
            "JOIN UrgentNeeds n ON n.need_id = u.need_id "
            "JOIN v_stock s ON s.item_id = n.item_id "
            f"WHERE n.status IN {OPEN_NEED_SQL} AND u.requested_quantity - u.allocated > 0 "
            "ORDER BY FIELD(u.priority,'Critical','High','Medium','Low'), u.need_id")
    except Error as err:
        show_error(err)
        st.stop()

    with tab_list:
        st.caption("Proposed = tentative (no stock reserved). Approved = stock reserved. "
                   "Shipped = stock left the warehouse. Cancelled = ignored (BR-24).")
        table(allocations)

    with tab_add:
        st.caption("Runs in a transaction with row locks (SELECT ... FOR UPDATE), so two coordinators "
                   "cannot reserve the same stock at the same time. The item is taken from the need.")
        table(open_needs)
        if not open_needs.empty:
            need_options = {f"#{r.need_id} {r.item_name} - {r.incident_name}": int(r.need_id)
                            for r in open_needs.itertuples()}
            with st.form("allocation_add"):
                chosen = st.selectbox("Need", list(need_options))
                quantity = st.number_input("Quantity to allocate", min_value=0.0, step=1.0, value=1.0)
                action = st.radio("Action", ["Approve now (reserve stock)", "Save as Proposed"])
                approved_by = st.text_input("Coordinator name")
                if st.form_submit_button("Save allocation"):
                    need_id = need_options[chosen]
                    approve = action.startswith("Approve")
                    try:
                        with transaction() as cur:
                            need = lock_need_and_item(cur, need_id)
                            if need["status"] not in OPEN_NEED_STATUSES:
                                raise RuleError("This need is not open for new allocations.")
                            qty = Decimal(str(quantity))
                            remaining = need["requested_quantity"] - confirmed_allocated(cur, need_id)
                            if qty > remaining:
                                raise RuleError(f"Only {remaining} of this need is still unallocated (BR-08).")
                            if approve:
                                available = available_stock(cur, need["item_id"])
                                if qty > available:
                                    raise RuleError(f"Only {available} available in stock (BR-09).")
                            cur.execute("INSERT INTO Allocations (need_id, allocated_quantity, status, approved_by) "
                                        "VALUES (%s,%s,%s,%s)",
                                        (need_id, qty, "Approved" if approve else "Proposed",
                                         text_or_none(approved_by) if approve else None))
                        flash("Allocation approved and stock reserved." if approve else
                              "Allocation saved as Proposed. It does not reserve stock until approved.")
                    except (Error, RuleError) as err:
                        show_error(err)

    with tab_approve:
        st.caption("Approving re-checks the need and the available stock under row locks, "
                   "because a Proposed allocation did not reserve anything.")
        proposed = allocations[allocations.status == "Proposed"] if not allocations.empty else allocations
        if not proposed.empty:
            prop_options = {f"#{r.allocation_id} {r.item_name} x {r.allocated_quantity:g} - {r.incident_name}":
                            int(r.allocation_id) for r in proposed.itertuples()}
            with st.form("allocation_approve"):
                chosen = st.selectbox("Proposed allocation", list(prop_options))
                approved_by = st.text_input("Approved by (coordinator name)")
                if st.form_submit_button("Approve"):
                    allocation_id = prop_options[chosen]
                    try:
                        with transaction() as cur:
                            cur.execute("SELECT need_id, allocated_quantity, status FROM Allocations "
                                        "WHERE allocation_id=%s FOR UPDATE", (allocation_id,))
                            alloc = cur.fetchone()
                            if alloc["status"] != "Proposed":
                                raise RuleError("Only a Proposed allocation can be approved.")
                            need = lock_need_and_item(cur, alloc["need_id"])
                            if need["status"] not in OPEN_NEED_STATUSES:
                                raise RuleError("The need is no longer open.")
                            qty = alloc["allocated_quantity"]
                            remaining = need["requested_quantity"] - confirmed_allocated(cur, alloc["need_id"])
                            if qty > remaining:
                                raise RuleError(f"Only {remaining} of this need is still unallocated (BR-08).")
                            available = available_stock(cur, need["item_id"])
                            if qty > available:
                                raise RuleError(f"Only {available} available in stock (BR-09).")
                            cur.execute("UPDATE Allocations SET status='Approved', approved_by=%s "
                                        "WHERE allocation_id=%s", (text_or_none(approved_by), allocation_id))
                        flash(f"Allocation #{allocation_id} approved and stock reserved.")
                    except (Error, RuleError) as err:
                        show_error(err)
        else:
            st.info("No proposed allocations.")

    with tab_cancel:
        st.caption("Allocations are never deleted. They are set to Cancelled and ignored in stock "
                   "calculations. An allocation already on a shipment cannot be cancelled.")
        active = allocations[allocations.status.isin(["Proposed", "Approved"])] if not allocations.empty else allocations
        if not active.empty:
            alloc_options = {f"#{r.allocation_id} {r.item_name} x {r.allocated_quantity:g} ({r.status})":
                             int(r.allocation_id) for r in active.itertuples()}
            chosen = st.selectbox("Allocation", list(alloc_options))
            if st.button("Cancel allocation"):
                try:
                    with transaction() as cur:
                        cur.execute("SELECT status FROM Allocations WHERE allocation_id=%s FOR UPDATE",
                                    (alloc_options[chosen],))
                        if cur.fetchone()["status"] not in ("Proposed", "Approved"):
                            raise RuleError("Only Proposed or Approved allocations can be cancelled.")
                        cur.execute("SELECT COUNT(*) AS n FROM ShipmentItems WHERE allocation_id=%s",
                                    (alloc_options[chosen],))
                        if cur.fetchone()["n"] > 0:
                            raise RuleError("This allocation is already on a shipment.")
                        cur.execute("UPDATE Allocations SET status='Cancelled' WHERE allocation_id=%s",
                                    (alloc_options[chosen],))
                    flash("Allocation cancelled.")
                except (Error, RuleError) as err:
                    show_error(err)
        else:
            st.info("No proposed or approved allocations.")

# ---------------------------------------------------------------------------
# Shipments (create, dispatch, receive, delete)
# ---------------------------------------------------------------------------
elif page == "Shipments":
    st.title("Shipments")
    tab_list, tab_lines, tab_add, tab_dispatch, tab_receive, tab_delete = st.tabs(
        ["List", "Shipment lines", "Create", "Dispatch", "Confirm receipt", "Delete"])
    try:
        shipments = query(
            "SELECT s.shipment_id, da.incident_name, s.disaster_area_id, s.shipment_status, s.created_at, "
            "s.dispatched_at, s.received_at, s.received_by, COUNT(si.shipment_item_id) AS item_lines "
            "FROM Shipments s "
            "JOIN DisasterAreas da ON da.disaster_area_id = s.disaster_area_id "
            "LEFT JOIN ShipmentItems si ON si.shipment_id = s.shipment_id "
            "GROUP BY s.shipment_id, da.incident_name, s.disaster_area_id, s.shipment_status, s.created_at, "
            "s.dispatched_at, s.received_at, s.received_by ORDER BY s.shipment_id DESC")
        area_options = options("SELECT disaster_area_id, CONCAT('#', disaster_area_id, ' ', incident_name) AS label "
                               "FROM DisasterAreas WHERE status='Active' ORDER BY disaster_area_id",
                               "label", "disaster_area_id")
    except Error as err:
        show_error(err)
        st.stop()

    def shipment_options(status):
        if shipments.empty:
            return {}
        rows = shipments[shipments.shipment_status == status]
        return {f"#{r.shipment_id} {r.incident_name}": int(r.shipment_id) for r in rows.itertuples()}

    with tab_list:
        table(shipments.drop(columns=["disaster_area_id"]) if not shipments.empty else shipments)

    with tab_lines:
        st.caption("Traceability: shipment line → allocation → need → item, with distributed quantity.")
        try:
            table(query(
                "SELECT si.shipment_item_id, si.shipment_id, s.shipment_status, si.allocation_id, "
                "a.need_id, i.item_name, si.quantity_shipped, "
                "COALESCE(SUM(dr.quantity_distributed),0) AS distributed "
                "FROM ShipmentItems si "
                "JOIN Shipments s ON s.shipment_id = si.shipment_id "
                "JOIN Allocations a ON a.allocation_id = si.allocation_id "
                "JOIN UrgentNeeds n ON n.need_id = a.need_id "
                "JOIN InventoryItems i ON i.item_id = n.item_id "
                "LEFT JOIN DistributionRecords dr ON dr.shipment_item_id = si.shipment_item_id "
                "GROUP BY si.shipment_item_id, si.shipment_id, s.shipment_status, si.allocation_id, "
                "a.need_id, i.item_name, si.quantity_shipped "
                "ORDER BY si.shipment_id DESC, si.shipment_item_id"))
        except Error as err:
            show_error(err)

    with tab_add:
        st.caption("A shipment can contain only Approved allocations of the SAME disaster area. "
                   "Each allocation can be shipped only once (UNIQUE allocation_id, BR-10).")
        if area_options:
            area = st.selectbox("Disaster area", list(area_options))
            ready = query(
                "SELECT a.allocation_id, i.item_name, a.allocated_quantity "
                "FROM Allocations a "
                "JOIN UrgentNeeds n ON n.need_id = a.need_id "
                "JOIN InventoryItems i ON i.item_id = n.item_id "
                "LEFT JOIN ShipmentItems si ON si.allocation_id = a.allocation_id "
                "WHERE a.status='Approved' AND n.disaster_area_id=%s AND si.shipment_item_id IS NULL",
                (area_options[area],))
            if ready.empty:
                st.info("No approved allocations are waiting for this area.")
            else:
                ready_options = {f"#{r.allocation_id} {r.item_name} x {r.allocated_quantity:g}": int(r.allocation_id)
                                 for r in ready.itertuples()}
                picked = st.multiselect("Allocations to load", list(ready_options), default=list(ready_options))
                if st.button("Create shipment") and picked:
                    try:
                        with transaction() as cur:
                            cur.execute("INSERT INTO Shipments (disaster_area_id) VALUES (%s)", (area_options[area],))
                            shipment_id = cur.lastrowid
                            for label in picked:
                                cur.execute(
                                    "SELECT a.allocated_quantity, a.status, n.disaster_area_id "
                                    "FROM Allocations a JOIN UrgentNeeds n ON n.need_id = a.need_id "
                                    "WHERE a.allocation_id=%s FOR UPDATE", (ready_options[label],))
                                alloc = cur.fetchone()
                                if alloc["disaster_area_id"] != area_options[area]:
                                    raise RuleError("Allocation belongs to another disaster area.")
                                if alloc["status"] != "Approved":
                                    raise RuleError("Only approved allocations can be shipped.")
                                # Shipped quantity = allocated quantity, so it can never exceed it.
                                cur.execute("INSERT INTO ShipmentItems (shipment_id, allocation_id, quantity_shipped) "
                                            "VALUES (%s,%s,%s)",
                                            (shipment_id, ready_options[label], alloc["allocated_quantity"]))
                        flash(f"Shipment #{shipment_id} created.")
                    except (Error, RuleError) as err:
                        show_error(err)

    with tab_dispatch:
        st.caption("Dispatching creates one OUT stock movement per shipment line (BR-11) and marks the "
                   "allocations as Shipped. Stock can never become negative (BR-25).")
        preparing = shipment_options("Preparing")
        if preparing:
            chosen = st.selectbox("Shipment", list(preparing), key="dispatch_pick")
            if st.button("Dispatch shipment"):
                try:
                    with transaction() as cur:
                        cur.execute("SELECT shipment_status FROM Shipments WHERE shipment_id=%s FOR UPDATE",
                                    (preparing[chosen],))
                        if cur.fetchone()["shipment_status"] != "Preparing":
                            raise RuleError("This shipment was already dispatched.")
                        cur.execute("SELECT si.shipment_item_id, si.allocation_id, si.quantity_shipped, "
                                    "n.item_id, a.status "
                                    "FROM ShipmentItems si "
                                    "JOIN Allocations a ON a.allocation_id = si.allocation_id "
                                    "JOIN UrgentNeeds n ON n.need_id = a.need_id "
                                    "WHERE si.shipment_id=%s FOR UPDATE", (preparing[chosen],))
                        lines = cur.fetchall()
                        if not lines:
                            raise RuleError("An empty shipment cannot be dispatched.")
                        # Lock each item and make sure on-hand stock covers the whole shipment
                        needed = defaultdict(Decimal)
                        for line in lines:
                            if line["status"] != "Approved":
                                raise RuleError(f"Allocation #{line['allocation_id']} is not Approved.")
                            needed[line["item_id"]] += line["quantity_shipped"]
                        for item_id, qty in needed.items():
                            cur.execute("SELECT item_id FROM InventoryItems WHERE item_id=%s FOR UPDATE", (item_id,))
                            cur.fetchone()
                            cur.execute("SELECT on_hand FROM v_stock WHERE item_id=%s", (item_id,))
                            on_hand = cur.fetchone()["on_hand"]
                            if qty > on_hand:
                                raise RuleError(f"Only {on_hand} on hand for item #{item_id}; "
                                                "stock cannot become negative (BR-25).")
                        for line in lines:
                            cur.execute("INSERT INTO StockMovements (item_id, movement_type, quantity, shipment_item_id) "
                                        "VALUES (%s,'OUT',%s,%s)",
                                        (line["item_id"], line["quantity_shipped"], line["shipment_item_id"]))
                            cur.execute("UPDATE Allocations SET status='Shipped' WHERE allocation_id=%s",
                                        (line["allocation_id"],))
                        cur.execute("UPDATE Shipments SET shipment_status='Dispatched', dispatched_at=NOW() "
                                    "WHERE shipment_id=%s", (preparing[chosen],))
                    flash("Shipment dispatched and stock reduced.")
                except (Error, RuleError) as err:
                    show_error(err)
        else:
            st.info("No shipments are being prepared.")

    with tab_receive:
        st.caption("A delivered shipment must have a receipt time and a name (BR-12, CHECK constraint). "
                   "Leave the name empty to see Error 3819. Delivery to the area does NOT fulfil a need: "
                   "only distribution to people does (BR-20).")
        dispatched = shipment_options("Dispatched")
        if dispatched:
            with st.form("receive"):
                chosen = st.selectbox("Shipment", list(dispatched))
                received_by = st.text_input("Received by")
                if st.form_submit_button("Confirm receipt"):
                    try:
                        execute("UPDATE Shipments SET shipment_status='Delivered', received_at=NOW(), received_by=%s "
                                "WHERE shipment_id=%s AND shipment_status='Dispatched'",
                                (text_or_none(received_by), dispatched[chosen]))
                        flash("Receipt confirmed.")
                    except Error as err:
                        show_error(err)
        else:
            st.info("No shipments are on the way.")

    with tab_delete:
        st.caption("A shipment with item lines cannot be deleted (Error 1451).")
        if not shipments.empty:
            all_options = {f"#{r.shipment_id} {r.incident_name} ({r.shipment_status})": int(r.shipment_id)
                           for r in shipments.itertuples()}
            chosen = st.selectbox("Shipment", list(all_options), key="ship_delete_pick")
            if st.button("Delete shipment"):
                try:
                    execute("DELETE FROM Shipments WHERE shipment_id=%s", (all_options[chosen],))
                    flash("Shipment deleted.")
                except Error as err:
                    show_error(err)

# ---------------------------------------------------------------------------
# Disaster areas (CREATE, READ, UPDATE)
# ---------------------------------------------------------------------------
elif page == "Disaster Areas":
    st.title("Disaster Areas")
    tab_list, tab_add, tab_edit = st.tabs(["List", "Add", "Edit"])
    try:
        areas = query(
            "SELECT da.disaster_area_id, da.incident_name, da.incident_type, d.district_name, d.city, "
            "da.status, da.created_at "
            "FROM DisasterAreas da JOIN Districts d ON d.district_id = da.district_id "
            "ORDER BY da.disaster_area_id")
        district_options = options("SELECT district_id, CONCAT(district_name, ' / ', city) AS label "
                                   "FROM Districts ORDER BY district_name", "label", "district_id")
    except Error as err:
        show_error(err)
        st.stop()
    incident_types = ["Earthquake", "Flood", "Fire", "Landslide", "Other"]

    with tab_list:
        table(areas)

    with tab_add:
        st.caption("Every disaster area belongs to exactly one district (BR-02).")
        with st.form("area_add", clear_on_submit=True):
            incident_name = st.text_input("Incident name")
            incident_type = st.selectbox("Incident type", incident_types)
            district = st.selectbox("District", list(district_options))
            if st.form_submit_button("Add disaster area"):
                try:
                    execute("INSERT INTO DisasterAreas (district_id, incident_name, incident_type) VALUES (%s,%s,%s)",
                            (district_options[district], text_or_none(incident_name), incident_type))
                    flash("Disaster area added.")
                except Error as err:
                    show_error(err)

    with tab_edit:
        if not areas.empty:
            area_pick = {f"#{r.disaster_area_id} {r.incident_name}": int(r.disaster_area_id)
                         for r in areas.itertuples()}
            chosen = st.selectbox("Disaster area", list(area_pick))
            row = areas[areas.disaster_area_id == area_pick[chosen]].iloc[0]
            with st.form("area_edit"):
                incident_name = st.text_input("Incident name", value=row.incident_name)
                incident_type = st.selectbox("Incident type", incident_types,
                                             index=incident_types.index(row.incident_type))
                status = st.selectbox("Status", ["Active", "Closed"], index=0 if row.status == "Active" else 1)
                if st.form_submit_button("Save changes"):
                    try:
                        execute("UPDATE DisasterAreas SET incident_name=%s, incident_type=%s, status=%s "
                                "WHERE disaster_area_id=%s",
                                (text_or_none(incident_name), incident_type, status, int(row.disaster_area_id)))
                        flash("Disaster area updated.")
                    except Error as err:
                        show_error(err)
        else:
            st.info("No disaster areas yet.")

# ---------------------------------------------------------------------------
# Volunteer calls: notifications (BR-16) and responses (BR-14, BR-15)
# ---------------------------------------------------------------------------
elif page == "Volunteer Calls":
    st.title("Volunteer Calls")
    st.info("Notifications are simulated: AidFlow records who should be contacted and on which channel, "
            "but it does not actually send SMS or e-mail messages.")
    tab_notifs, tab_send, tab_responses, tab_respond = st.tabs(
        ["Notifications", "Send notifications", "Responses", "Record a response"])
    try:
        notifications = query(
            "SELECT vn.notification_id, vn.need_id, i.item_name, da.incident_name, v.full_name AS volunteer, "
            "vn.channel, vn.delivery_status, vn.sent_at "
            "FROM VolunteerNotifications vn "
            "JOIN Volunteers v ON v.volunteer_id = vn.volunteer_id "
            "JOIN UrgentNeeds n ON n.need_id = vn.need_id "
            "JOIN InventoryItems i ON i.item_id = n.item_id "
            "JOIN DisasterAreas da ON da.disaster_area_id = n.disaster_area_id "
            "ORDER BY vn.notification_id DESC")
        responses = query(
            "SELECT r.response_id, r.need_id, i.item_name, da.incident_name, v.full_name AS volunteer, "
            "r.response, r.responded_at "
            "FROM VolunteerResponses r "
            "JOIN Volunteers v ON v.volunteer_id = r.volunteer_id "
            "JOIN UrgentNeeds n ON n.need_id = r.need_id "
            "JOIN InventoryItems i ON i.item_id = n.item_id "
            "JOIN DisasterAreas da ON da.disaster_area_id = n.disaster_area_id "
            "ORDER BY r.response_id DESC")
        need_options = options(
            "SELECT n.need_id, CONCAT('#', n.need_id, ' ', i.item_name, ' - ', da.incident_name) AS label "
            "FROM UrgentNeeds n "
            "JOIN InventoryItems i ON i.item_id = n.item_id "
            "JOIN DisasterAreas da ON da.disaster_area_id = n.disaster_area_id "
            f"WHERE n.status IN {OPEN_NEED_SQL} ORDER BY n.need_id", "label", "need_id")
    except Error as err:
        show_error(err)
        st.stop()

    with tab_notifs:
        table(notifications)

    with tab_send:
        st.caption("Creates one notification record per channel for every ACTIVE volunteer registered in "
                   "the district of the need. A volunteer is notified only once per need and channel (BR-16).")
        if need_options:
            chosen = st.selectbox("Need", list(need_options), key="notify_need")
            need_id = need_options[chosen]
            candidates = query(
                "SELECT v.volunteer_id, v.full_name, v.phone, v.email, v.skills "
                "FROM UrgentNeeds n "
                "JOIN DisasterAreas da ON da.disaster_area_id = n.disaster_area_id "
                "JOIN Volunteers v ON v.district_id = da.district_id AND v.registration_status = 'Active' "
                "WHERE n.need_id = %s ORDER BY v.full_name", (need_id,))
            table(privacy(candidates))
            channels = st.multiselect("Channels", ["SMS", "EMAIL"], default=["SMS"])
            if st.button("Send notifications") and channels and not candidates.empty:
                try:
                    created = 0
                    with transaction() as cur:
                        for channel in channels:
                            # Skip volunteers already notified on this channel; e-mail needs an address
                            cur.execute(
                                "INSERT INTO VolunteerNotifications (need_id, volunteer_id, channel, delivery_status, sent_at) "
                                "SELECT n.need_id, v.volunteer_id, %s, 'Sent', NOW() "
                                "FROM UrgentNeeds n "
                                "JOIN DisasterAreas da ON da.disaster_area_id = n.disaster_area_id "
                                "JOIN Volunteers v ON v.district_id = da.district_id AND v.registration_status = 'Active' "
                                "WHERE n.need_id = %s "
                                "AND (%s = 'SMS' OR v.email IS NOT NULL) "
                                "AND NOT EXISTS (SELECT 1 FROM VolunteerNotifications x "
                                "                WHERE x.need_id = n.need_id AND x.volunteer_id = v.volunteer_id "
                                "                AND x.channel = %s)",
                                (channel, need_id, channel, channel))
                            created += cur.rowcount
                    flash(f"{created} notification record(s) created (simulated, no message was sent).")
                except (Error, RuleError) as err:
                    show_error(err)
        else:
            st.info("There are no open needs.")

    with tab_responses:
        table(responses)

    with tab_respond:
        st.caption("Availability belongs to a specific need, not to the volunteer (BR-14). A volunteer can "
                   "answer a need only once (BR-15): a second answer gives Error 1062.")
        if need_options:
            chosen = st.selectbox("Need", list(need_options), key="respond_need")
            need_id = need_options[chosen]
            notified = options(
                "SELECT DISTINCT v.volunteer_id, CONCAT('#', v.volunteer_id, ' ', v.full_name) AS label "
                "FROM VolunteerNotifications vn JOIN Volunteers v ON v.volunteer_id = vn.volunteer_id "
                "WHERE vn.need_id = %s ORDER BY v.volunteer_id", "label", "volunteer_id", (need_id,))
            if notified:
                with st.form("response_add"):
                    volunteer = st.selectbox("Volunteer (notified for this need)", list(notified))
                    answer = st.selectbox("Response", ["Available", "Unavailable"])
                    if st.form_submit_button("Save response"):
                        try:
                            execute("INSERT INTO VolunteerResponses (need_id, volunteer_id, response) VALUES (%s,%s,%s)",
                                    (need_id, notified[volunteer], answer))
                            flash("Response saved.")
                        except Error as err:
                            show_error(err)
            else:
                st.info("No volunteer has been notified for this need yet. Send notifications first.")
        else:
            st.info("There are no open needs.")

# ---------------------------------------------------------------------------
# Distribution (tasks + records, updates need status)
# ---------------------------------------------------------------------------
elif page == "Distribution":
    st.title("Distribution")
    tab_list, tab_task, tab_assign, tab_record = st.tabs(
        ["Records", "Create task", "Volunteer assignments", "Record distribution"])
    try:
        records = query(
            "SELECT dr.distribution_id, t.task_id, t.task_description, a.need_id, i.item_name, "
            "dr.quantity_distributed, dr.distributed_at, dr.recorded_by "
            "FROM DistributionRecords dr "
            "JOIN DistributionTasks t ON t.task_id = dr.task_id "
            "JOIN ShipmentItems si ON si.shipment_item_id = dr.shipment_item_id "
            "JOIN Allocations a ON a.allocation_id = si.allocation_id "
            "JOIN UrgentNeeds n ON n.need_id = a.need_id "
            "JOIN InventoryItems i ON i.item_id = n.item_id ORDER BY dr.distribution_id DESC")
        area_options = options("SELECT disaster_area_id, CONCAT('#', disaster_area_id, ' ', incident_name) AS label "
                               "FROM DisasterAreas WHERE status='Active' ORDER BY disaster_area_id",
                               "label", "disaster_area_id")
        # All open tasks (any type) can receive volunteers ...
        open_tasks = query("SELECT task_id, disaster_area_id, task_type, task_description FROM DistributionTasks "
                           f"WHERE task_status IN {OPEN_TASK_SQL} ORDER BY task_id")
        # ... but only Distribution tasks can record a distribution (BR-21)
        distribution_tasks = open_tasks[open_tasks.task_type == "Distribution"] if not open_tasks.empty else open_tasks
    except Error as err:
        show_error(err)
        st.stop()

    with tab_list:
        table(records)

    with tab_task:
        with st.form("task_add", clear_on_submit=True):
            area = st.selectbox("Disaster area", list(area_options))
            task_type = st.selectbox("Task type", ["Distribution", "Unloading", "Sorting", "Other"])
            description = st.text_input("Description")
            if st.form_submit_button("Create task"):
                try:
                    execute("INSERT INTO DistributionTasks (disaster_area_id, task_type, task_description) "
                            "VALUES (%s,%s,%s)", (area_options[area], task_type, text_or_none(description)))
                    flash("Task created.")
                except Error as err:
                    show_error(err)

    with tab_record:
        st.caption("Only a Planned/InProgress task of type Distribution can be used (BR-21). Goods must "
                   "come from a Delivered shipment (BR-22) of the same disaster area as the task (BR-23). "
                   "Distributed quantity cannot exceed the shipped quantity (BR-19). The need status is "
                   "recalculated from distributed quantities; a Closed need stays Closed (BR-20).")
        if distribution_tasks.empty:
            st.info("Create a task of type Distribution first.")
        else:
            task_options = {f"#{r.task_id} {r.task_description}": (int(r.task_id), int(r.disaster_area_id))
                            for r in distribution_tasks.itertuples()}
            chosen_task = st.selectbox("Distribution task", list(task_options))
            task_id, task_area = task_options[chosen_task]
            lines = query(
                "SELECT si.shipment_item_id, si.shipment_id, i.item_name, si.quantity_shipped, "
                "COALESCE(SUM(dr.quantity_distributed),0) AS distributed "
                "FROM ShipmentItems si "
                "JOIN Shipments s ON s.shipment_id = si.shipment_id "
                "JOIN Allocations a ON a.allocation_id = si.allocation_id "
                "JOIN UrgentNeeds n ON n.need_id = a.need_id "
                "JOIN InventoryItems i ON i.item_id = n.item_id "
                "LEFT JOIN DistributionRecords dr ON dr.shipment_item_id = si.shipment_item_id "
                "WHERE s.shipment_status='Delivered' AND s.disaster_area_id=%s "
                "GROUP BY si.shipment_item_id, si.shipment_id, i.item_name, si.quantity_shipped "
                "HAVING distributed < si.quantity_shipped", (task_area,))
            if lines.empty:
                st.info("No delivered goods are waiting to be distributed in this area.")
            else:
                line_options = {
                    f"Shipment #{r.shipment_id}: {r.item_name} ({r.quantity_shipped - r.distributed:g} left)":
                        int(r.shipment_item_id) for r in lines.itertuples()}
                with st.form("distribution_add"):
                    chosen_line = st.selectbox("Delivered goods", list(line_options))
                    quantity = st.number_input("Quantity distributed", min_value=0.0, step=1.0, value=1.0)
                    recorded_by = st.text_input("Recorded by")
                    if st.form_submit_button("Save record"):
                        shipment_item_id = line_options[chosen_line]
                        try:
                            with transaction() as cur:
                                # Re-check the task under a lock (BR-21)
                                cur.execute("SELECT task_type, task_status, disaster_area_id FROM DistributionTasks "
                                            "WHERE task_id=%s FOR UPDATE", (task_id,))
                                task = cur.fetchone()
                                if task["task_type"] != "Distribution":
                                    raise RuleError("Only a Distribution task can record a distribution (BR-21).")
                                if task["task_status"] not in ("Planned", "InProgress"):
                                    raise RuleError("This task is no longer open.")
                                # Lock the shipment line and check shipment status and area (BR-22, BR-23)
                                cur.execute("SELECT si.allocation_id, si.quantity_shipped, s.shipment_status, "
                                            "s.disaster_area_id, a.need_id "
                                            "FROM ShipmentItems si "
                                            "JOIN Shipments s ON s.shipment_id = si.shipment_id "
                                            "JOIN Allocations a ON a.allocation_id = si.allocation_id "
                                            "WHERE si.shipment_item_id=%s FOR UPDATE", (shipment_item_id,))
                                line = cur.fetchone()
                                if line["shipment_status"] != "Delivered":
                                    raise RuleError("Goods can be distributed only from a Delivered shipment (BR-22).")
                                if line["disaster_area_id"] != task["disaster_area_id"]:
                                    raise RuleError("The task and the shipment belong to different "
                                                    "disaster areas (BR-23).")
                                cur.execute("SELECT COALESCE(SUM(quantity_distributed),0) AS total "
                                            "FROM DistributionRecords WHERE shipment_item_id=%s", (shipment_item_id,))
                                done = cur.fetchone()["total"]
                                qty = Decimal(str(quantity))
                                if qty > line["quantity_shipped"] - done:
                                    raise RuleError(f"Only {line['quantity_shipped'] - done} left from this "
                                                    "shipment line (BR-19).")
                                cur.execute("INSERT INTO DistributionRecords (task_id, shipment_item_id, "
                                            "quantity_distributed, recorded_by) VALUES (%s,%s,%s,%s)",
                                            (task_id, shipment_item_id, qty, text_or_none(recorded_by)))
                                need_id = line["need_id"]
                                new_status = recalc_need_status(cur, need_id)
                                cur.execute("UPDATE DistributionTasks SET task_status='InProgress' "
                                            "WHERE task_id=%s AND task_status='Planned'", (task_id,))
                            flash(f"Distribution recorded. Need #{need_id} is now {new_status}.")
                        except (Error, RuleError) as err:
                            show_error(err)

    with tab_assign:
        st.caption("Assignments must reference an existing task and volunteer (BR-17). The same volunteer "
                   "cannot be assigned to the same task twice (Error 1062).")
        try:
            assignments = query(
                "SELECT va.assignment_id, t.task_id, t.task_type, t.task_description, v.full_name AS volunteer, "
                "va.assignment_status, va.assigned_at "
                "FROM VolunteerAssignments va "
                "JOIN DistributionTasks t ON t.task_id = va.task_id "
                "JOIN Volunteers v ON v.volunteer_id = va.volunteer_id "
                "ORDER BY va.assignment_id DESC")
            volunteer_options = options(
                "SELECT volunteer_id, CONCAT('#', volunteer_id, ' ', full_name) AS label FROM Volunteers "
                "WHERE registration_status = 'Active' ORDER BY volunteer_id", "label", "volunteer_id")
        except Error as err:
            show_error(err)
            st.stop()
        table(assignments)

        if open_tasks.empty or not volunteer_options:
            st.info("An open task and an active volunteer are needed.")
        else:
            task_pick = {f"#{r.task_id} [{r.task_type}] {r.task_description}": int(r.task_id)
                         for r in open_tasks.itertuples()}
            with st.form("assignment_add"):
                st.markdown("**Assign a volunteer to a task**")
                task = st.selectbox("Task", list(task_pick))
                volunteer = st.selectbox("Volunteer", list(volunteer_options))
                if st.form_submit_button("Assign volunteer"):
                    try:
                        execute("INSERT INTO VolunteerAssignments (task_id, volunteer_id) VALUES (%s,%s)",
                                (task_pick[task], volunteer_options[volunteer]))
                        flash("Volunteer assigned.")
                    except Error as err:
                        show_error(err)

        if not assignments.empty:
            statuses = ["Assigned", "Accepted", "Declined", "Completed", "Cancelled"]
            assignment_pick = {f"#{r.assignment_id} {r.volunteer} - task #{r.task_id} ({r.assignment_status})":
                               int(r.assignment_id) for r in assignments.itertuples()}
            with st.form("assignment_edit"):
                st.markdown("**Update an assignment**")
                chosen = st.selectbox("Assignment", list(assignment_pick))
                status = st.selectbox("New status", statuses)
                if st.form_submit_button("Update status"):
                    try:
                        execute("UPDATE VolunteerAssignments SET assignment_status=%s WHERE assignment_id=%s",
                                (status, assignment_pick[chosen]))
                        flash("Assignment updated.")
                    except Error as err:
                        show_error(err)
