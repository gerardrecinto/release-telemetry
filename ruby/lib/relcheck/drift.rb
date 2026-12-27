# frozen_string_literal: true

module Relcheck
  # Lists what someone changed outside Terraform, from `terraform show -json tfplan`.
  # Prints attribute names only. Values can hold secrets.
  module Drift
    Change = Struct.new(:address, :action, :attributes)

    def self.from_plan(plan)
      unless plan.is_a?(Hash) && plan["format_version"]
        raise ArgumentError, "not a Terraform plan: no format_version. Use: terraform show -json tfplan"
      end

      plan.fetch("resource_drift", []).map do |resource|
        change = resource.fetch("change")
        before = change["before"] || {}
        after = change["after"] || {}
        changed = (before.keys | after.keys).reject { |key| before[key] == after[key] }
        Change.new(resource.fetch("address"), change.fetch("actions").join("+"), changed.sort)
      end
    end

    def self.render(changes)
      return "no drift" if changes.empty?

      lines = changes.map do |c|
        c.action == "delete" ? "  #{c.address}: deleted" : "  #{c.address}: #{c.attributes.join(', ')}"
      end
      ["#{changes.size} changed outside Terraform", *lines].join("\n")
    end
  end
end
