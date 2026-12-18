-- v0.2 one-shot administrator-requested screenshots.
CREATE TABLE screenshot_requests (
  id          uuid PRIMARY KEY,
  employee_id uuid NOT NULL REFERENCES employees(id) ON DELETE CASCADE,
  device_id   uuid NOT NULL REFERENCES devices(id) ON DELETE CASCADE,
  admin_id    uuid REFERENCES admins(id) ON DELETE SET NULL,
  admin_name  text NOT NULL,
  status      text NOT NULL CHECK (status IN ('pending', 'completed', 'expired', 'failed')),
  created_at  bigint NOT NULL,
  expires_at  bigint NOT NULL,
  completed_at bigint,
  screenshot_id uuid REFERENCES screenshots(id) ON DELETE SET NULL
);
CREATE INDEX screenshot_requests_device_pending ON screenshot_requests (device_id, status, expires_at);
CREATE INDEX screenshot_requests_employee_created ON screenshot_requests (employee_id, created_at);
